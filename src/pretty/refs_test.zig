//! `refs.filter` against `git for-each-ref`, `git branch --list` and `git
//! tag --list`: the same repository, the same arguments, the same bytes.

const repeat = @import("shakedown").corpus.repeat;
const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const filter = @import("refs.zig");
const hash = @import("../hash/hash.zig");
const cancel = @import("../testing/cancel.zig");
const lying_graph = @import("../testing/lying_graph.zig");
const repo_mod = @import("../repo/repo.zig");
const gitdate = @import("../text.zig").date;
const testgit = @import("../testing/git.zig");
const color = @import("../config/color.zig");
const shakedown = @import("shakedown");

const Repository = repo_mod.Repository;
const Oid = hash.Oid;

/// The time the fixture's relative dates are measured from.
const now: i64 = testgit.fixture_date + 400 * 86400;

const Utc = struct {
    fn at(_: *const gitdate.LocalZone, _: i64) gitdate.LocalTime {
        return .{ .offset_minutes = 0, .name = "UTC" };
    }
};
const utc: gitdate.LocalZone = .{ .vtable = &.{ .at = Utc.at } };
const clock: gitdate.Clock = .{ .now = gitdate.timestamp(now), .local = &utc };

fn oidOf(gpa: Allocator, io: Io, git: *testgit.Repo, rev: []const u8) !Oid {
    _ = gpa;
    const text = try git.line(io, &.{ "rev-parse", rev });
    defer git.gpa.free(text);
    return Oid.parse(.sha1, text);
}

/// Options parsed from `args` as the command would parse them; slices
/// are `arena`'s.
const Parsed = struct {
    format: ?[]const u8 = null,
    quote: filter.Quote = .none,
    sort: std.ArrayList(filter.SortKey) = .empty,
    no_sort: bool = false,
    patterns: std.ArrayList([]const u8) = .empty,
    exclude: std.ArrayList([]const u8) = .empty,
    points_at: std.ArrayList(Oid) = .empty,
    contains: std.ArrayList(Oid) = .empty,
    no_contains: std.ArrayList(Oid) = .empty,
    merged: std.ArrayList(Oid) = .empty,
    no_merged: std.ArrayList(Oid) = .empty,
    /// `--forked=`, as given; `compare` reads them as `forkedPattern` does.
    forked: std.ArrayList([]const u8) = .empty,
    count: usize = 0,
    ignore_case: bool = false,
    omit_empty: bool = false,
    root_refs: bool = false,
    start_after: ?[]const u8 = null,
    which: filter.Branches = .local,
    verbose: u2 = 0,
    abbrev: ?u32 = null,
    lines: u32 = 0,
    /// `--color=<when>` and `--no-color`.
    color: ?color.When = null,
};

fn parseArgs(arena: Allocator, io: Io, git: *testgit.Repo, args: []const []const u8) !Parsed {
    var p: Parsed = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const value = struct {
            fn of(a: []const u8, prefix: []const u8) ?[]const u8 {
                return if (std.mem.startsWith(u8, a, prefix)) a[prefix.len..] else null;
            }
        }.of;
        if (value(arg, "--format=")) |v| {
            p.format = v;
        } else if (value(arg, "--sort=")) |v| {
            try p.sort.append(arena, .parse(v));
        } else if (std.mem.eql(u8, arg, "--no-sort")) {
            p.no_sort = true;
        } else if (value(arg, "--count=")) |v| {
            p.count = try std.fmt.parseUnsigned(usize, v, 10);
        } else if (value(arg, "--exclude=")) |v| {
            try p.exclude.append(arena, v);
        } else if (value(arg, "--points-at=")) |v| {
            try p.points_at.append(arena, try oidOf(arena, io, git, v));
        } else if (value(arg, "--contains=")) |v| {
            try p.contains.append(arena, try oidOf(arena, io, git, v));
        } else if (value(arg, "--no-contains=")) |v| {
            try p.no_contains.append(arena, try oidOf(arena, io, git, v));
        } else if (value(arg, "--merged=")) |v| {
            try p.merged.append(arena, try oidOf(arena, io, git, v));
        } else if (value(arg, "--no-merged=")) |v| {
            try p.no_merged.append(arena, try oidOf(arena, io, git, v));
        } else if (value(arg, "--forked=")) |v| {
            try p.forked.append(arena, v);
        } else if (value(arg, "--start-after=")) |v| {
            p.start_after = v;
        } else if (value(arg, "--abbrev=")) |v| {
            p.abbrev = try std.fmt.parseUnsigned(u32, v, 10);
        } else if (std.mem.eql(u8, arg, "--no-abbrev")) {
            p.abbrev = 0;
        } else if (std.mem.eql(u8, arg, "--ignore-case") or std.mem.eql(u8, arg, "-i")) {
            p.ignore_case = true;
        } else if (std.mem.eql(u8, arg, "--omit-empty")) {
            p.omit_empty = true;
        } else if (std.mem.eql(u8, arg, "--include-root-refs")) {
            p.root_refs = true;
        } else if (std.mem.eql(u8, arg, "--shell")) {
            p.quote = .shell;
        } else if (std.mem.eql(u8, arg, "--perl")) {
            p.quote = .perl;
        } else if (std.mem.eql(u8, arg, "--python")) {
            p.quote = .python;
        } else if (std.mem.eql(u8, arg, "--tcl")) {
            p.quote = .tcl;
        } else if (std.mem.eql(u8, arg, "-r")) {
            p.which = .remote;
        } else if (std.mem.eql(u8, arg, "-a")) {
            p.which = .all;
        } else if (std.mem.eql(u8, arg, "-v")) {
            p.verbose += 1;
        } else if (std.mem.eql(u8, arg, "-vv")) {
            p.verbose = 2;
        } else if (value(arg, "-n")) |v| {
            p.lines = if (v.len == 0) 1 else try std.fmt.parseUnsigned(u32, v, 10);
        } else if (value(arg, "--color=")) |v| {
            p.color = try color.parseWhen(v);
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            p.color = .never;
        } else if (std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "-l")) {
            // listing is what is compared
        } else {
            try p.patterns.append(arena, arg);
        }
    }
    return p;
}

const Command = enum { for_each_ref, branch, tag };

/// The first line that differs, git's and ours, with what led up to it.
fn reportFirstDifference(theirs: []const u8, ours: []const u8) void {
    var a = std.mem.splitScalar(u8, theirs, '\n');
    var b = std.mem.splitScalar(u8, ours, '\n');
    var n: usize = 1;
    while (true) : (n += 1) {
        const x = a.next();
        const y = b.next();
        if (x == null and y == null) return;
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) {
            std.debug.print("line {d}\n  git:   {?s}\n  relic: {?s}\n", .{ n, x, y });
            if (x != null and y != null) {
                var i: usize = 0;
                while (i < x.?.len and i < y.?.len and x.?[i] == y.?[i]) i += 1;
                std.debug.print("  from byte {d}: git {s} | relic {s}\n", .{ i, x.?[i..@min(x.?.len, i + 60)], y.?[i..@min(y.?.len, i + 60)] });
            }
            return;
        }
    }
}

/// `compare` with one more argument after `args`.
fn compareWith(gpa: Allocator, io: Io, git: *testgit.Repo, command: Command, args: []const []const u8, last: []const u8) !void {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(gpa);
    try all.appendSlice(gpa, args);
    try all.append(gpa, last);
    return compare(gpa, io, git, command, all.items);
}

/// `git <command> <args>` and the library's listing, byte for byte.
fn compare(gpa: Allocator, io: Io, git: *testgit.Repo, command: Command, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, switch (command) {
        .for_each_ref => "for-each-ref",
        .branch => "branch",
        .tag => "tag",
    });
    if (command != .for_each_ref) try argv.append(gpa, "--list");
    try argv.appendSlice(gpa, args);
    const theirs = try git.run(io, argv.items);
    defer gpa.free(theirs);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parseArgs(arena, io, git, args);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    var context: filter.Context = .{ .clock = clock };
    context.clock.locale_date_full_year = try localeDateFullYear(gpa, io, git);
    // git's output here is not a terminal: `auto` is no colour
    const output: color.Output = .{ .asked = p.color };
    const branch_colors = try filter.BranchColors.configured(repo.configuration(), output);
    switch (command) {
        .for_each_ref => {
            // for-each-ref reads no colour setting, `color.ui` included
            context.color = try color.wanted(null, &.{}, output);
            var keys: std.ArrayList(filter.SortKey) = .empty;
            if (!p.no_sort) {
                try keys.append(arena, .{ .atom = "refname" });
                try keys.appendSlice(arena, p.sort.items);
            }
            try filter.listRefs(gpa, io, &ours.writer, &repo, .{
                .filter = .{
                    .kinds = if (p.root_refs) .{ .branches = true, .remotes = true, .tags = true, .others = true, .detached_head = true, .root_refs = true } else .regular,
                    .patterns = p.patterns.items,
                    .ignore_case = p.ignore_case,
                    .exclude = p.exclude.items,
                    .points_at = p.points_at.items,
                    .contains = p.contains.items,
                    .no_contains = p.no_contains.items,
                    .merged = p.merged.items,
                    .no_merged = p.no_merged.items,
                    .start_after = p.start_after,
                },
                .sort = keys.items,
                .sort_options = .{ .ignore_case = p.ignore_case },
                .format = p.format,
                .quote = p.quote,
                .count = p.count,
                .omit_empty = p.omit_empty,
                .context = context,
            });
        },
        .branch => try filter.listBranches(gpa, io, &ours.writer, &repo, .{
            .which = p.which,
            .patterns = p.patterns.items,
            .verbose = p.verbose,
            .abbrev = p.abbrev,
            .sort = p.sort.items,
            .no_sort = p.no_sort,
            .ignore_case = p.ignore_case,
            .contains = p.contains.items,
            .no_contains = p.no_contains.items,
            .merged = p.merged.items,
            .no_merged = p.no_merged.items,
            .points_at = p.points_at.items,
            .forked = forked: {
                const patterns = try arena.alloc([]const u8, p.forked.items.len);
                for (p.forked.items, patterns) |arg, *pattern| pattern.* = (try filter.forkedPattern(arena, io, &repo, arg)) orelse return error.NotABranchOrPattern;
                break :forked patterns;
            },
            .format = p.format,
            .omit_empty = p.omit_empty,
            .colors = if (branch_colors) |*c| c else null,
            .context = context,
        }),
        .tag => try filter.listTags(gpa, io, &ours.writer, &repo, .{
            .patterns = p.patterns.items,
            .lines = p.lines,
            .sort = p.sort.items,
            .no_sort = p.no_sort,
            .ignore_case = p.ignore_case,
            .contains = p.contains.items,
            .no_contains = p.no_contains.items,
            .merged = p.merged.items,
            .no_merged = p.no_merged.items,
            .points_at = p.points_at.items,
            .format = p.format,
            .omit_empty = p.omit_empty,
            .context = ctx: {
                var c = context;
                c.color = try color.wanted(repo.configuration(), &.{}, output);
                break :ctx c;
            },
        }),
    }
    if (!std.mem.eql(u8, theirs, ours.written())) {
        std.debug.print("git {s}", .{argv.items[0]});
        for (args) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print(": the listings differ\n", .{});
        reportFirstDifference(theirs, ours.written());
        return error.TestExpectedEqual;
    }
}

/// Git uses the host C library for `%x`; macOS releases disagree on its
/// year width. Supply that locale property separately from the ref dates.
fn localeDateFullYear(gpa: Allocator, io: Io, git: *testgit.Repo) !bool {
    if (builtin.target.os.tag == .windows) return false;
    const date = try git.line(io, &.{ "log", "--ignore-missing", "-1", "--branches", "--format=%cd", "--date=format:%x" });
    defer gpa.free(date);
    const slash = std.mem.findScalarLast(u8, date, '/') orelse return error.TestUnexpectedResult;
    return date.len - slash - 1 == 4;
}

/// A repository with every kind of ref the atoms tell apart: branches
/// ahead, behind and gone from their upstreams, one following a local
/// branch, nested and non-ASCII names, annotated, lightweight and nested
/// tags, tags on a tree and a blob, a symbolic remote `HEAD`, notes, packed
/// and loose refs, a mailmapped author and a second worktree.
fn buildFixture(io: Io, git: *testgit.Repo, env: *std.process.Environ.Map) !void {
    git.environ = env;
    var date: i64 = testgit.fixture_date;
    const step = struct {
        fn next(e: *std.process.Environ.Map, d: *i64, by: i64) !void {
            d.* += by;
            try testgit.setDate(e, d.*);
        }
    }.next;
    try git.writeFile(io, "a.txt", "one\n");
    try git.exec(io, &.{ "add", "a.txt" });
    try git.exec(io, &.{ "commit", "-q", "-m", "First commit\n\nWith a body\nof two lines.\n" });
    try git.exec(io, &.{ "branch", "old" });
    try step(env, &date, 3600);
    try git.writeFile(io, "a.txt", "two\n");
    try git.exec(io, &.{ "-c", "user.name=Other Person", "-c", "user.email=other@example.com", "commit", "-q", "-am", "Second: a subject\nthat runs on\n\nand a body" });
    try git.writeFile(io, ".mailmap", "Proper Name <proper@example.com> <other@example.com>\n");
    try step(env, &date, 86400 * 3);
    try git.exec(io, &.{ "tag", "-a", "v1.0", "-m", "Release 1.0\n\nNotes for it.\n-----BEGIN PGP SIGNATURE-----\nnot really\n-----END PGP SIGNATURE-----\n" });
    try git.exec(io, &.{ "tag", "v1.0-rc1", "HEAD~1" });
    try git.exec(io, &.{ "tag", "-a", "v1.0-rc2", "-m", "rc2", "HEAD~1" });
    try git.exec(io, &.{ "tag", "v1.2" });
    try git.exec(io, &.{ "tag", "v1.10" });
    // git peels a tag of a tag all the way for `*` atoms and `--points-at`
    // from 2.44 on, and one step before
    try git.exec(io, &.{ "tag", "-a", "v2.0", "-m", "A tag of a tag", "v1.0" });
    try git.exec(io, &.{ "tag", "tree-tag", "HEAD^{tree}" });
    try git.exec(io, &.{ "tag", "-a", "blob-tag", "-m", "A tag of a blob", "HEAD:a.txt" });
    try git.exec(io, &.{ "tag", "Upper" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "feature" });
    try step(env, &date, 7200);
    try git.writeFile(io, "b.txt", "feature\n");
    try git.exec(io, &.{ "add", "b.txt" });
    try git.exec(io, &.{ "commit", "-q", "-m", "Feature work" });
    try step(env, &date, 600);
    try git.writeFile(io, "b.txt", "feature, more\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "More feature work" });
    try git.exec(io, &.{ "branch", "fix/one", "HEAD~1" });
    try git.exec(io, &.{ "branch", "caf\xc3\xa9", "HEAD~1" });
    try git.exec(io, &.{ "branch", "local" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try step(env, &date, 86400 * 30);
    try git.writeFile(io, "c.txt", "main\n");
    try git.exec(io, &.{ "add", "c.txt" });
    try git.exec(io, &.{ "commit", "-q", "-m", "Main moves on" });
    try git.exec(io, &.{ "notes", "add", "-m", "a note", "HEAD" });

    try git.setConfig(io, "remote.origin.url", "https://example.com/repo.git");
    try git.setConfig(io, "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*");
    try git.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD~1" });
    try git.exec(io, &.{ "update-ref", "refs/remotes/origin/feature", "feature~1" });
    try git.exec(io, &.{ "update-ref", "refs/remotes/origin/old", "feature" });
    // before 2.40, git shortened refs/remotes/<name>/HEAD to <name>/HEAD
    try git.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    for ([_][2][]const u8{
        .{ "branch.main.remote", "origin" },            .{ "branch.main.merge", "refs/heads/main" },
        .{ "branch.feature.remote", "origin" },         .{ "branch.feature.merge", "refs/heads/feature" },
        .{ "branch.old.remote", "origin" },             .{ "branch.old.merge", "refs/heads/old" },
        .{ "branch.fix/one.remote", "origin" },         .{ "branch.fix/one.merge", "refs/heads/gone" },
        .{ "branch.local.remote", "." },                .{ "branch.local.merge", "refs/heads/main" },
        .{ "branch.caf\xc3\xa9.pushRemote", "origin" },
    }) |pair| try git.setConfig(io, pair[0], pair[1]);
    try git.exec(io, &.{ "pack-refs", "--all" });
    // a loose ref over a packed one, and one only loose
    try step(env, &date, 60);
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "Loose again" });
    try git.exec(io, &.{ "update-ref", "refs/other/thing", "HEAD~2" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "wt", "elsewhere", "old" });
}

fn fixture(gpa: Allocator, io: Io) !struct { git: testgit.Repo, env: *std.process.Environ.Map } {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    const env = try gpa.create(std.process.Environ.Map);
    errdefer gpa.destroy(env);
    env.* = try git.isolated.?.clone(gpa);
    errdefer env.deinit();
    var now_buf: [32]u8 = undefined;
    try env.put("GIT_TEST_DATE_NOW", try std.mem.print(&now_buf, "{d}", .{now}));
    try env.put("TZ", "UTC");
    try buildFixture(io, &git, env);
    return .{ .git = git, .env = env };
}

fn release(gpa: Allocator, f: anytype) void {
    f.git.deinit();
    f.env.deinit();
    gpa.destroy(f.env);
}

const every_ref_atom =
    "%(refname)|%(refname:short)|%(refname:lstrip=1)|%(refname:lstrip=-1)|%(refname:strip=2)|%(refname:rstrip=1)|%(refname:rstrip=-2)|%(refname:lstrip=9)" ++
    "|%(objecttype)|%(objectsize)|%(objectname)|%(objectname:short)|%(objectname:short=10)|%(objectname:short=2)" ++
    "|%(tree)|%(tree:short)|%(parent)|%(parent:short)|%(numparent)|%(object)|%(type)|%(tag)" ++
    "|%(author)|%(authorname)|%(authoremail)|%(authordate)|%(committer)|%(committername)|%(committeremail)|%(committerdate)" ++
    "|%(tagger)|%(taggername)|%(taggeremail)|%(taggerdate)|%(creator)|%(creatordate)" ++
    "|%(subject)|%(body)|%(contents)|%(contents:subject)|%(contents:body)|%(contents:signature)|%(contents:lines=1)|%(contents:lines=3)" ++
    "|%(upstream)|%(upstream:short)|%(upstream:track)|%(upstream:trackshort)|%(upstream:track,nobracket)|%(upstream:lstrip=2)" ++
    "|%(push)|%(push:short)|%(push:track)|%(push:trackshort)|%(push:remotename)" ++
    "|%(symref)|%(symref:short)|%(symref:rstrip=1)|%(flag)|%(HEAD)|%(color:red)%(color:reset)|%(worktreepath)" ++
    "|%(*objectname)|%(*objecttype)|%(*objectsize)|%(*objectname:short)|%(*subject)|%(*authorname)|%(*committerdate)|%(*creatordate)|%(*tagger)|%(*refname)|%(*body)" ++
    "|%%|%(refname)%%(refname)|%41|%x|%(upstream:remotename)";

test "every atom git offers for refs comes out as git's for-each-ref writes it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    try compare(gpa, io, git, .for_each_ref, &.{});
    try compare(gpa, io, git, .for_each_ref, &.{"--format=" ++ every_ref_atom});
    // dates in every mode git can show without a terminal or a locale
    inline for (.{ "", ":default", ":iso", ":iso8601", ":rfc", ":short", ":raw", ":unix", ":relative", ":local", ":iso-local", ":raw-local", ":format:%Y-%m-%d %H:%M:%S %z %j %a %b %A %B %%", ":format-local:%Y%m%d %s", ":auto:iso" }) |mode| {
        try compare(gpa, io, git, .for_each_ref, &.{"--format=%(authordate" ++ mode ++ ")|%(committerdate" ++ mode ++ ")|%(taggerdate" ++ mode ++ ")|%(creatordate" ++ mode ++ ")"});
    }
    // the C99 and POSIX conversions, where the C library has them
    if (builtin.target.os.tag != .windows) {
        try compare(gpa, io, git, .for_each_ref, &.{"--format=%(creatordate:format:%F %T %D %e %R %r %u %V %G %g %C %y %U %W %w %I %p %n %t)|%(creatordate:format-local:%c %x %X %h)"});
    }
    // the flags that fill a number, which every C library but Microsoft's has
    if (builtin.target.os.tag != .windows) {
        try compare(gpa, io, git, .for_each_ref, &.{"--format=%(creatordate:format:%-d %-m %-H %-M %-S %-I %-j %-e|%_d %_m %_H %_j|%0e %0d %-Od)"});
    }
    // GNU's hours padded with a space, which glibc and Apple's C library have
    // and musl's has not: its strftime writes nothing for a conversion it
    // lacks, and git's for-each-ref, which takes nothing written as a buffer
    // too small, grows it until it runs out of memory (Alpine's git, and
    // the held git on riscv64, built with musl)
    if (builtin.target.os.tag != .windows and !builtin.target.abi.isMusl()) {
        try compare(gpa, io, git, .for_each_ref, &.{"--format=%(creatordate:format:%k %l)|%(creatordate:format-local:%k %l)"});
    }
    // a time in UTC is written with `Z` from 2.45 on
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(authordate:iso-strict)|%(taggerdate:iso8601-strict)|%(creatordate:iso-strict-local)"});
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(contents:size)|%(objectsize:disk)|%(deltabase)|%(upstream:remoteref)|%(push:remoteref)"});
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(subject:sanitize)|%(authoremail:trim)|%(authoremail:localpart)|%(*authoremail:trim)|%(raw:size)|%(authordate:human)"});
    try compare(gpa, io, git, .for_each_ref, &.{ "--perl", "--format=%(raw)" });
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(describe)|%(describe:tags)|%(describe:abbrev=4)|%(describe:match=v1*,exclude=*rc*)|%(describe:tags=no,abbrev=0)|%(*describe)"});
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(signature)|%(signature:grade)|%(signature:signer)|%(signature:key)|%(signature:fingerprint)|%(signature:primarykeyfingerprint)|%(signature:trustlevel)"});
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(authorname:mailmap)|%(authoremail:mailmap)|%(authoremail:mailmap,trim)|%(authoremail:localpart,mailmap)|%(committername:mailmap)|%(*authorname:mailmap)"});
    // git pack-objects makes a delta and the sizes on disk change
    try git.exec(io, &.{ "repack", "-adq" });
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(objectsize:disk)|%(deltabase)|%(*objectsize:disk)|%(*deltabase)"});
}

test "blocks, quoting and literals are written as git writes them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    const blocks = "%(align:30)%(refname:short)%(end)|%(align:30,right)%(refname:short)%(end)|%(align:width=31,position=middle)%(refname:short)%(end)|%(align:5)%(refname)%(end)" ++
        "|%(if)%(upstream)%(then)tracks %(upstream:short)%(else)tracks nothing%(end)" ++
        "|%(if:equals=commit)%(objecttype)%(then)a commit%(end)" ++
        "|%(if:notequals=refs/heads)%(refname:rstrip=-2)%(then)not a branch%(else)a branch%(end)" ++
        "|%(if)%(*objectname)%(then)peels to %(*objecttype)%(end)" ++
        "|%(align:20,right)%(if)%(HEAD)%(then)[%(refname:short)]%(else)%(refname:short)%(end)%(end)" ++
        "|%(if)%(symref)%(then)%(if)%(HEAD)%(then)nested%(else)no%(end)%(end)";
    try compare(gpa, io, git, .for_each_ref, &.{"--format=" ++ blocks});
    inline for (.{ "--shell", "--perl", "--python", "--tcl" }) |quote| {
        try compare(gpa, io, git, .for_each_ref, &.{ quote, "--format=ref=%(refname) subject=%(subject) body=%(contents) " ++ blocks });
    }
    try compare(gpa, io, git, .for_each_ref, &.{ "--shell", "--format=%(refname)!%(contents:body)'" });
    try compare(gpa, io, git, .for_each_ref, &.{ "--omit-empty", "--format=%(if)%(upstream)%(then)%(refname)%(end)" });
    try compare(gpa, io, git, .for_each_ref, &.{ "--count=3", "--format=%(refname)" });
}

test "sort keys, version sort and versionsort.suffix order refs as git orders them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    const format = "--format=%(refname) %(objectname:short) %(creatordate:unix)";
    inline for (.{
        &.{"--sort=refname"},
        &.{"--sort=-refname"},
        &.{"--sort=objectsize"},
        &.{"--sort=-objectsize"},
        &.{"--sort=creatordate"},
        &.{"--sort=-creatordate"},
        &.{ "--sort=objecttype", "--sort=-creatordate" },
        &.{ "--sort=-creatordate", "--sort=objecttype" },
        &.{"--sort=version:refname"},
        &.{"--sort=-v:refname"},
        &.{"--sort=authorname"},
        &.{"--sort=upstream"},
        &.{"--sort=*objectname"},
        &.{"--sort=numparent"},
        &.{"--sort=HEAD"},
        &.{ "--sort=refname", "--ignore-case" },
    }) |args| try compareWith(gpa, io, git, .for_each_ref, args, format);
    try compare(gpa, io, git, .for_each_ref, &.{ "--sort=contents:size", format });
    try compare(gpa, io, git, .for_each_ref, &.{ "--no-sort", format });
    try git.setConfig(io, "versionsort.suffix", "-rc");
    try compare(gpa, io, git, .tag, &.{"--sort=version:refname"});
    try compare(gpa, io, git, .tag, &.{"--sort=-version:refname"});
    try git.exec(io, &.{ "config", "--unset", "versionsort.suffix" });
    try git.setConfig(io, "versionsort.prereleaseSuffix", "-rc2");
    try git.exec(io, &.{ "config", "--add", "versionsort.prereleaseSuffix", "-rc1" });
    try compare(gpa, io, git, .tag, &.{"--sort=v:refname"});
    try git.setConfig(io, "tag.sort", "-version:refname");
    try compare(gpa, io, git, .tag, &.{});
    try compare(gpa, io, git, .tag, &.{"--sort=refname"});
    try git.setConfig(io, "branch.sort", "-committerdate");
    try compare(gpa, io, git, .branch, &.{"-a"});
}

test "patterns, exclusions and reachability choose refs as git chooses them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    const format = "--format=%(refname)";
    inline for (.{
        &.{"refs/heads"},
        &.{"refs/heads/"},
        &.{"refs/heads/f"},
        &.{"refs/heads/f*"},
        &.{"refs/heads/fix"},
        &.{ "refs/tags/v1*", "refs/remotes" },
        &.{"refs/*/main"},
        // git's wildmatch: a `**` that is not a whole component is a `*`,
        // and a pattern too long for one call on the stack is compiled.
        &.{"refs/remo**/main"},
        &.{"refs/heads/[f]*"},
        &.{"refs/*/f?x*"},
        &.{"refs/heads/" ++ repeat("*", 1100)},
        &.{ "--ignore-case", "refs/tags/[U]pper" },
        &.{ "--ignore-case", "refs/tags/upper" },
        &.{"--points-at=main"},
        &.{"--points-at=v1.0"},
        &.{"--points-at=main~2"},
        &.{"--contains=main~2"},
        &.{"--contains=feature"},
        &.{ "--contains=main", "--contains=feature" },
        &.{"--no-contains=feature~1"},
        &.{"--merged=main"},
        &.{"--merged=feature"},
        &.{ "--merged=main", "--merged=feature" },
        &.{"--no-merged=main"},
        &.{ "--merged=feature", "--no-merged=main~2" },
    }) |args| try compareWith(gpa, io, git, .for_each_ref, args, format);
    try compare(gpa, io, git, .for_each_ref, &.{ "--exclude=refs/tags", "--exclude=refs/remotes/origin/old", format });
    try git.exec(io, &.{ "update-ref", "ORIG_HEAD", "main~1" });
    try compare(gpa, io, git, .for_each_ref, &.{ "--include-root-refs", format ++ " %(objectname)" });
    try compare(gpa, io, git, .for_each_ref, &.{ "--start-after=refs/heads/main", format });
    try compare(gpa, io, git, .for_each_ref, &.{ "--start-after=refs/heads/f", format });
}

test "branch and tag listings read as git branch and git tag print them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    inline for (.{
        &.{},
        &.{"-a"},
        &.{"-r"},
        &.{"-v"},
        &.{"-vv"},
        &.{ "-a", "-v" },
        &.{ "-a", "-vv" },
        &.{ "-r", "-v" },
        &.{ "-v", "--abbrev=10" },
        &.{ "-v", "--no-abbrev" },
        &.{"f*"},
        &.{ "-a", "*main" },
        &.{ "-i", "CAF*" },
        &.{"--contains=feature~1"},
        &.{"--merged=main"},
        &.{"--no-merged=main"},
        &.{"--points-at=main"},
        &.{"--sort=-committerdate"},
        &.{ "--format=%(refname:short) %(upstream:track)", "-a" },
    }) |args| try compare(gpa, io, git, .branch, args);
    inline for (.{
        &.{},
        &.{"v1*"},
        &.{ "-i", "upper" },
        &.{"-n"},
        &.{"-n3"},
        &.{"--sort=-taggerdate"},
        &.{"--contains=main~2"},
        &.{"--no-contains=main~3"},
        &.{"--merged=main~2"},
        &.{"--points-at=main~2"},
        &.{"--format=%(refname:strip=2) %(objecttype) %(*objecttype)"},
    }) |args| try compare(gpa, io, git, .tag, args);

    // a detached HEAD, from a checkout git records in the reflog
    try git.exec(io, &.{ "checkout", "-q", "v1.0" });
    try compare(gpa, io, git, .branch, &.{});
    try compare(gpa, io, git, .branch, &.{"-v"});
    try git.exec(io, &.{ "checkout", "-q", "HEAD~1" });
    try compare(gpa, io, git, .branch, &.{"-a"});
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try git.exec(io, &.{ "checkout", "-q", "--detach" });
    try compare(gpa, io, git, .branch, &.{});
}

test "colour comes out as git's for-each-ref, branch and tag write it: %(color:...), the reset at the end, color.branch.<slot>, color.ui read or not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    const formats = .{
        "--format=%(color:red)%(refname:short)",
        "--format=%(color:bold blue)%(refname)%(color:reset)|%(objectname:short)",
        "--format=%(align:30,left)%(color:green)%(refname:short)%(end)%(if)%(upstream)%(then)%(color:#ff00aa)%(upstream:short)%(end)",
        "--format=%(color:reset)x%(color:yellow)",
    };
    inline for (formats) |format| {
        try compare(gpa, io, git, .for_each_ref, &.{ "--color=always", format });
        try compare(gpa, io, git, .for_each_ref, &.{ "--color=always", "--shell", format });
        try compare(gpa, io, git, .for_each_ref, &.{format});
        try compare(gpa, io, git, .tag, &.{ "--color=always", format });
        try compare(gpa, io, git, .branch, &.{ "--color=always", "-a", format });
    }
    inline for (.{ &.{"--color=always"}, &.{ "--color=always", "-a" }, &.{ "--color=always", "-r" }, &.{ "--color=always", "-v" }, &.{ "--color=always", "-vv" }, &.{ "--color=always", "-a", "-v" }, &.{ "--color=always", "-a", "-vv" }, &.{ "--color=always", "-r", "-v" } }) |args| {
        try compare(gpa, io, git, .branch, args);
    }
    // `color.ui` reaches tag and branch, not for-each-ref
    try git.setConfig(io, "color.ui", "always");
    try compare(gpa, io, git, .for_each_ref, &.{formats[0]});
    try compare(gpa, io, git, .tag, &.{formats[0]});
    try compare(gpa, io, git, .branch, &.{ "-a", "-vv" });
    try git.setConfig(io, "color.branch", "never");
    try compare(gpa, io, git, .branch, &.{ "-a", "-v" });
    try git.exec(io, &.{ "config", "--unset", "color.branch" });
    for ([_][2][]const u8{
        .{ "color.branch.current", "magenta ul" },
        .{ "color.branch.local", "dim" },
        .{ "color.branch.remote", "#123456" },
        .{ "color.branch.upstream", "normal" },
        .{ "color.branch.worktree", "bold" },
        .{ "color.branch.reset", "reverse" },
        .{ "color.branch.plain", "red" },
    }) |setting| try git.setConfig(io, setting[0], setting[1]);
    inline for (.{ &.{}, &.{"-a"}, &.{"-vv"}, &.{ "-a", "-v" } }) |args| try compare(gpa, io, git, .branch, args);

    // a colour that does not parse is refused even where none is written
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var l = filter.Listing.init(gpa, io, &repo, .{});
    defer l.deinit();
    try expect.failure(error.BadFieldArgument, l.parseFormat("%(color:bogus)", .none));
    git.report_failures = false;
    defer git.report_failures = true;
    try expect.failure(error.GitFailed, git.run(io, &.{ "for-each-ref", "--format=%(color:bogus)" }));
}

test "ahead-behind and is-base answer as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(refname) %(ahead-behind:main) %(ahead-behind:feature) %(ahead-behind:old)"});
    try compare(gpa, io, git, .for_each_ref, &.{ "--sort=-ahead-behind:main", "--format=%(refname) %(ahead-behind:main)" });
    try compare(gpa, io, git, .for_each_ref, &.{ "refs/heads", "--format=%(refname)%(is-base:feature)%(is-base:main) %(is-base:old)" });
}

test "ahead and behind are git's where one side's commits are dated long before the fork" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const Made = struct { branch: []const u8, mark: usize, from: usize, date: u64 };
    var made: [10]Made = undefined;
    made[0..3].* = .{
        .{ .branch = "main", .mark = 1, .from = 0, .date = 1_700_000_800 },
        .{ .branch = "main", .mark = 2, .from = 1, .date = 1_700_000_900 },
        .{ .branch = "main", .mark = 3, .from = 2, .date = 1_700_001_000 },
    };
    for (made[3..], 1..) |*each, n| each.* = .{ .branch = "side", .mark = 3 + n, .from = if (n == 1) 2 else 2 + n, .date = 100_000_000 + n };
    for (made) |each| {
        try stream.print(gpa, "commit refs/heads/{s}\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ each.branch, each.mark, each.date });
        if (each.from != 0) try stream.print(gpa, "from :{d}\n", .{each.from});
        try stream.append(gpa, '\n');
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try git.exec(io, &.{ "branch", "-q", "--set-upstream-to=side", "main" });
    try git.exec(io, &.{ "branch", "-q", "--set-upstream-to=main", "side" });
    for ([_]bool{ false, true }) |with_graph| {
        if (with_graph) try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
        try compare(gpa, io, &git, .for_each_ref, &.{"--format=%(refname) %(ahead-behind:main) %(ahead-behind:side) %(upstream:track)"});
    }
    const counted = try git.line(io, &.{ "rev-list", "--left-right", "--count", "main...side" });
    defer gpa.free(counted);
    try std.testing.expectEqualStrings("1\t7", counted);
    const listed = try git.run(io, &.{ "for-each-ref", "--format=%(ahead-behind:side)", "refs/heads/main" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("1 7\n", listed);
}

test "ahead-behind tells a commit both reach whatever its date, and the tracking counts are git's walk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    // The first commit leads to the fork, the thirteenth, by commits all
    // dated before it, and to main's own side by one.
    const Made = struct { branch: []const u8 = "main", mark: usize, from: usize, merged: ?usize = null, date: u64 };
    var made: [16]Made = undefined;
    made[0] = .{ .mark = 1, .from = 0, .date = 1_700_000_500 };
    for (made[1..13], 2..) |*each, mark| each.* = .{ .mark = mark, .from = mark - 1, .date = 1_700_000_020 - mark };
    made[13..].* = .{
        .{ .mark = 14, .from = 1, .date = 1_700_002_000 },
        .{ .mark = 15, .from = 14, .merged = 13, .date = 1_700_003_000 },
        .{ .branch = "side", .mark = 16, .from = 13, .date = 1_700_002_500 },
    };
    for (made) |each| {
        try stream.print(gpa, "reset refs/heads/{s}\ncommit refs/heads/{s}\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ each.branch, each.branch, each.mark, each.date });
        if (each.from != 0) try stream.print(gpa, "from :{d}\n", .{each.from});
        if (each.merged) |mark| try stream.print(gpa, "merge :{d}\n", .{mark});
        try stream.append(gpa, '\n');
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try git.exec(io, &.{ "branch", "-q", "--set-upstream-to=side", "main" });
    try git.exec(io, &.{ "branch", "-q", "--set-upstream-to=main", "side" });
    for ([_]bool{ false, true }) |with_graph| {
        if (with_graph) try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
        // Apart: in one listing with the counts, git's walk for the tracking
        // counts goes by what they left behind, and says 2.
        try compare(gpa, io, &git, .for_each_ref, &.{"--format=%(refname) %(ahead-behind:main) %(ahead-behind:side)"});
        try compare(gpa, io, &git, .for_each_ref, &.{"--format=%(refname) %(upstream:track)"});
    }
    for ([_][2][]const u8{ .{ "--format=%(ahead-behind:side)", "2 1\n" }, .{ "--format=%(upstream:track)", "[ahead 3, behind 1]\n" } }) |asked| {
        const listed = try git.run(io, &.{ "for-each-ref", asked[0], "refs/heads/main" });
        defer gpa.free(listed);
        try std.testing.expectEqualStrings(asked[1], listed);
    }
}

/// `format` of `main`, worked out in a mebibyte.
fn ofMain(io: Io, gpa: Allocator, git: *testgit.Repo, format: []const u8) ![]u8 {
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const room = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(room);
    var bounded: std.heap.FixedBufferAllocator = .init(room);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try filter.listRefs(bounded.allocator(), io, &out.writer, &repo, .{ .filter = .{ .patterns = &.{"refs/heads/main"} }, .format = format });
    return out.toOwnedSlice();
}

const across = [_]struct { format: []const u8, sound: []const u8 }{
    .{ .format = "%(ahead-behind:side)", .sound = "1 1\n" },
    .{ .format = "%(is-base:side)", .sound = "(side)\n" },
};

test "ahead-behind ends where a commit-graph dates a commit before its parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try lying_graph.forked(0, .dates);
    defer git.deinit();
    const sound = try ofMain(io, gpa, &git, across[0].format);
    defer gpa.free(sound);
    try std.testing.expectEqualStrings(across[0].sound, sound);
    // side's corrected date is its own again: the fork is counted as main's
    // before side is taken.
    try lying_graph.lie(&git, "side", .corrected_date, 0);
    gpa.free(try ofMain(io, gpa, &git, across[0].format));
}

test "ahead-behind and is-base end where a commit-graph makes a commit its own ancestor" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Its own parent, and its child's child.
    for ([_]struct { rev: []const u8, parent: []const u8 }{
        .{ .rev = "main", .parent = "main" },
        .{ .rev = "main~2", .parent = "main" },
    }) |case| {
        var git = try lying_graph.forked(3, .levels);
        defer git.deinit();
        try lying_graph.lie(&git, case.rev, .parent, try lying_graph.positionOf(&git, case.parent));
        for (across) |asked| {
            errdefer std.debug.print("{s}, {s} its own ancestor\n", .{ asked.format, case.rev });
            gpa.free(try ofMain(io, gpa, &git, asked.format));
        }
    }
}

test "ahead-behind and is-base can be canceled while they work out a history's generations" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const commits = 300;
    var git = try lying_graph.forked(commits, .levels);
    defer git.deinit();
    for (across) |asked| {
        errdefer std.debug.print("{s}\n", .{asked.format});
        var counter = cancel.counted(io);
        const listed = try ofMain(counter.io(), gpa, &git, asked.format);
        defer gpa.free(listed);
        try std.testing.expectEqualStrings(asked.sound, listed);
        try std.testing.expect(cancel.points(&counter) > commits);
        try cancel.expectCanceled(io, commits / 2, 0, ofMain, .{ gpa, &git, asked.format });
    }
}

test "a listing asks history once for all its refs, and through the commit-graph where there is one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const commits = 120;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    // Every commit in a file of its own, so that reading one opens one.
    try git.setConfig(io, "fastimport.unpackLimit", "100000");
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (1..commits + 1) |mark| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ mark, 1_700_000_000 + mark * 60 });
        if (mark > 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
        try stream.print(gpa, "\nreset refs/heads/b{d}\nfrom :{d}\n\n", .{ mark, mark });
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try git.exec(io, &.{ "pack-refs", "--all" });

    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    for ([_]bool{ false, true }) |with_graph| {
        if (with_graph) try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
        try compare(gpa, io, &git, .branch, &.{"--merged=b50"});
        try compare(gpa, io, &git, .branch, &.{"--no-merged=b50"});
        const main = try oidOf(gpa, io, &git, "main");
        var repo = try Repository.open(gpa, faults.io(), git.dir, .{});
        defer repo.deinit(faults.io());
        faults.reset();
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try filter.listBranches(gpa, faults.io(), &out.writer, &repo, .{ .merged = &.{main} });
        // A few files for each ref and one walk, where a walk for each ref
        // opens sixty times as many as there are commits.
        try std.testing.expect(faults.count(.dirOpenFile) < 20 * commits);
        if (!with_graph) continue;
        faults.reset();
        out.clearRetainingCapacity();
        try filter.listRefs(gpa, faults.io(), &out.writer, &repo, .{ .format = "%(refname) %(ahead-behind:main)" });
        try std.testing.expect(faults.count(.dirOpenFile) < 20 * commits);
        const theirs = try git.run(io, &.{ "for-each-ref", "--format=%(refname) %(ahead-behind:main)" });
        defer gpa.free(theirs);
        try std.testing.expectEqualStrings(theirs, out.written());
    }
}

test "a listing that asks what an object is does not read it, and one that does lets go of it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const large = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(large);
    @memset(large, 'x');
    const blob = b: {
        const said = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, large);
        defer gpa.free(said);
        break :b try gpa.dupe(u8, std.mem.trimEnd(u8, said, "\n"));
    };
    defer gpa.free(blob);
    try git.exec(io, &.{ "tag", "blob", blob });
    try git.exec(io, &.{ "tag", "-a", "-m", "a blob", "of-blob", blob });
    try git.exec(io, &.{ "tag", "-a", "-m", "a tag", "of-tag", "of-blob" });
    {
        var repo = try Repository.open(gpa, io, git.dir, .{ .odb = .{ .max_object_bytes = .fromRaw(1 << 12) } });
        defer repo.deinit(io);
        for ([_][]const u8{
            "%(objectname) %(objecttype)\t%(refname)",
            "%(objectsize) %(raw:size) %(subject)",
            "%(*objectname) %(*objecttype) %(*objectsize) %(*raw:size) %(*subject)",
        }) |text| {
            const arg = try gpa.print("--format={s}", .{text});
            defer gpa.free(arg);
            const theirs = try git.run(io, &.{ "for-each-ref", "--sort=objectsize", arg });
            defer gpa.free(theirs);
            var ours: Io.Writer.Allocating = .init(gpa);
            defer ours.deinit();
            try filter.listRefs(gpa, io, &ours.writer, &repo, .{ .sort = &.{ .{ .atom = "refname" }, .{ .atom = "objectsize" } }, .format = text });
            try std.testing.expectEqualStrings(theirs, ours.written());
        }
    }

    // Twenty blobs written whole, and none held once it is.
    for (0..20) |n| {
        var name_buf: [32]u8 = undefined;
        try git.exec(io, &.{ "tag", try std.mem.print(&name_buf, "blob-{d}", .{n}), blob });
    }
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var l = filter.Listing.init(gpa, io, &repo, .{});
    defer l.deinit();
    try l.collect(.{});
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    try l.write(&ours.writer, try l.parseFormat("%(refname) %(raw) %(*raw)", .none), .{});
    try std.testing.expect(ours.written().len > 20 * large.len);
    try std.testing.expect(l.arena.queryCapacity() < 2 * large.len);
}

test "what points at an object is asked of the tags alone, as git asks it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const large = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(large);
    @memset(large, 'x');
    const said = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, large);
    defer gpa.free(said);
    try git.exec(io, &.{ "tag", "blob", std.mem.trimEnd(u8, said, "\n") });
    try git.exec(io, &.{ "tag", "-a", "-m", "a blob", "of-blob", "blob" });
    try git.exec(io, &.{ "tag", "-a", "-m", "a tag", "of-tag", "of-blob" });
    // A tag of a blob that is not here.
    const written = try git.runInput(io, &.{ "hash-object", "-t", "tag", "-w", "--stdin" },
        \\object 1234567890123456789012345678901234567890
        \\type blob
        \\tag of-absent
        \\tagger a <a@example.com> 0 +0000
        \\
        \\a blob
        \\
    );
    defer gpa.free(written);
    try git.exec(io, &.{ "update-ref", "refs/tags/of-absent", std.mem.trimEnd(u8, written, "\n") });

    var repo = try Repository.open(gpa, io, git.dir, .{ .odb = .{ .max_object_bytes = .fromRaw(1 << 12) } });
    defer repo.deinit(io);
    for ([_][]const u8{ "blob", "of-blob", "of-tag" }) |name| {
        const arg = try gpa.print("--points-at={s}", .{name});
        defer gpa.free(arg);
        const theirs = try git.run(io, &.{ "tag", arg });
        defer gpa.free(theirs);
        var ours: Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        try filter.listTags(gpa, io, &ours.writer, &repo, .{ .points_at = &.{try oidOf(gpa, io, &git, name)} });
        try std.testing.expectEqualStrings(theirs, ours.written());
    }
}

test "a listing sorted by one base and written with formats that name others answers each as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    var repo = try Repository.open(gpa, io, f.git.dir, .{});
    defer repo.deinit(io);
    var l = filter.Listing.init(gpa, io, &repo, .{});
    defer l.deinit();
    try l.collect(.{});
    try l.sort(&.{ .{ .atom = "refname" }, .{ .atom = "is-base:main" }, .{ .atom = "ahead-behind:main" } }, .{});
    for ([_][]const u8{
        "%(refname) %(ahead-behind:feature)",
        "%(refname) %(ahead-behind:old) %(ahead-behind:main)",
        "%(refname) %(is-base:feature)",
        "%(refname) %(is-base:old)%(is-base:main)",
    }) |text| {
        const arg = try gpa.print("--format={s}", .{text});
        defer gpa.free(arg);
        const theirs = try f.git.run(io, &.{ "for-each-ref", "--sort=refname", "--sort=is-base:main", "--sort=ahead-behind:main", arg });
        defer gpa.free(theirs);
        var ours: Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        try l.write(&ours.writer, try l.parseFormat(text, .none), .{});
        try std.testing.expectEqualStrings(theirs, ours.written());
    }
}

test "a ref whose object is not here is listed by name, and an atom that reads the object fails as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    const git = &f.git;
    const absent = "1234567890123456789012345678901234567890\n";
    try git.writeFile(io, ".git/refs/heads/absent", absent);
    try git.writeFile(io, ".git/refs/tags/absent", absent);
    try git.writeFile(io, ".git/refs/heads/to-absent", "ref: refs/heads/absent\n");
    // Refs that resolve nowhere, which git leaves out.
    try git.writeFile(io, ".git/refs/heads/dangling", "ref: refs/heads/nowhere\n");
    try git.writeFile(io, ".git/refs/heads/loop", "ref: refs/heads/loop\n");
    try git.writeFile(io, ".git/refs/heads/long", "ref: refs/heads/" ++ @as([300]u8, @splat('x')) ++ "\n");
    try compare(gpa, io, git, .for_each_ref, &.{"--format=%(refname) %(objectname) %(objectname:short) %(symref) %(ahead-behind:main)"});
    inline for (.{ &.{"--contains=main~2"}, &.{"--no-contains=main~2"}, &.{"--merged=main"}, &.{"--no-merged=main~2"} }) |args| {
        try compareWith(gpa, io, git, .for_each_ref, args, "--format=%(refname)");
    }
    try compare(gpa, io, git, .branch, &.{});
    // `-v` lists what is a commit
    try compare(gpa, io, git, .branch, &.{"-v"});
    try compare(gpa, io, git, .tag, &.{});

    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.MissingObject, filter.listRefs(gpa, io, &out.writer, &repo, .{}));
    try expect.failure(error.MissingObject, filter.listRefs(gpa, io, &out.writer, &repo, .{ .sort = &.{.{ .atom = "objectsize" }}, .format = "%(refname)" }));
    try expect.failure(error.MissingObject, filter.listRefs(gpa, io, &out.writer, &repo, .{ .format = "%(objectsize:disk)" }));
    try expect.failure(error.MissingObject, filter.listTags(gpa, io, &out.writer, &repo, .{ .points_at = &.{try oidOf(gpa, io, git, "main")} }));
    git.report_failures = false;
    defer git.report_failures = true;
    inline for (.{
        &.{"for-each-ref"},
        &.{ "for-each-ref", "--sort=objectsize", "--format=%(refname)" },
        &.{ "for-each-ref", "--format=%(objectsize:disk)" },
        &.{ "tag", "--points-at=main" },
    }) |args| try expect.failure(error.GitFailed, git.run(io, args));
}

test "a format git refuses is refused by name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try fixture(gpa, io);
    defer release(gpa, &f);
    var repo = try Repository.open(gpa, io, f.git.dir, .{});
    defer repo.deinit(io);
    var l = filter.Listing.init(gpa, io, &repo, .{});
    defer l.deinit();
    try expect.failure(error.UnknownField, l.parseFormat("%(nothing)", .none));
    try expect.failure(error.MalformedFormat, l.parseFormat("%(refname", .none));
    try expect.failure(error.BadFieldArgument, l.parseFormat("%(refname:long)", .none));
    try expect.failure(error.BadFieldArgument, l.parseFormat("%(objecttype:x)", .none));
    try expect.failure(error.BadFieldArgument, l.parseFormat("%(align)", .none));
    try expect.failure(error.BadFieldArgument, l.parseFormat("%(color:nonsense)", .none));
    try expect.failure(error.RawNeedsBinarySafeQuote, l.parseFormat("%(raw)", .shell));
    try expect.failure(error.RejectedField, l.parseFormat("%(rest)", .none));
    try expect.failure(error.UnknownDateFormat, l.parseFormat("%(authordate:sometime)", .none));
    try expect.failure(error.UnknownCommit, l.parseFormat("%(ahead-behind:nowhere)", .none));
    try l.collect(.{});
    const unbalanced = try l.parseFormat("%(if)%(refname)", .none);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.UnbalancedBlock, l.formatItem(gpa, &out.writer, 0, unbalanced));
    const stray = try l.parseFormat("%(end)", .none);
    try expect.failure(error.UnbalancedBlock, l.formatItem(gpa, &out.writer, 0, stray));
}

test "for-each-ref from a linked worktree lists what git's lists, in both ref formats" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var main = try testgit.Repo.init(gpa, io, format.initArgs());
            defer main.deinit();
            try main.writeFile(io, "f", "1\n");
            try main.exec(io, &.{ "add", "f" });
            try main.exec(io, &.{ "commit", "-q", "-m", "one" });
            try main.writeFile(io, "f", "2\n");
            try main.exec(io, &.{ "commit", "-q", "-am", "two" });
            try main.exec(io, &.{ "tag", "-a", "-m", "the tag", "v1" });
            try main.exec(io, &.{ "worktree", "add", "-q", "-b", "wt", "linked", "HEAD~1" });
            // Each worktree's own refs: the main worktree's bisection and a
            // ref of the linked worktree's, which neither lists for the
            // other.
            try main.exec(io, &.{ "bisect", "start", "HEAD", "HEAD~1" });
            var linked_dir = try main.dir.openDir(io, "linked", .{ .iterate = true });
            defer linked_dir.close(io);
            var linked: testgit.Repo = .{ .gpa = gpa, .tmp = undefined, .dir = linked_dir };
            try linked.exec(io, &.{ "update-ref", "refs/worktree/mine", "HEAD" });
            try linked.exec(io, &.{ "update-ref", "refs/bisect/theirs", "HEAD" });

            for ([_]*testgit.Repo{ &linked, &main }) |r| {
                try compare(gpa, io, r, .for_each_ref, &.{});
                try compare(gpa, io, r, .for_each_ref, &.{"--format=%(refname) %(objectname) %(HEAD) %(worktreepath) %(*objectname)"});
                try compare(gpa, io, r, .for_each_ref, &.{ "--format=%(refname)", "refs/bisect/", "refs/worktree/" });
                try compare(gpa, io, r, .for_each_ref, &.{ "--include-root-refs", "--format=%(refname) %(objectname) %(symref)" });
            }
        }
    }.inFormat);
}

test "--forked lists the branches git 2.56's does: an upstream named whole, by a glob, by a remote's HEAD, with patterns and --no-merged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // t3200's setup: `origin` with `one` and `two`, `other` with
    // `foreign`, and local branches tracking each and a local one.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const []const u8{
        &.{ "commit", "-q", "--allow-empty", "-m", "base" },
        &.{ "branch", "one" },
        &.{ "branch", "two" },
        &.{ "init", "-q", "--bare", ".git/upstream.git" },
        &.{ "push", "-q", ".git/upstream.git", "main", "one", "two" },
        &.{ "branch", "-D", "one", "two" },
        &.{ "remote", "add", "-f", "origin", ".git/upstream.git" },
        &.{ "remote", "set-head", "origin", "main" },
        &.{ "branch", "-q", "--set-upstream-to=origin/main", "main" },
        &.{ "init", "-q", "-b", "main", ".git/other" },
        &.{ "-C", ".git/other", "commit", "-q", "--allow-empty", "-m", "other-base" },
        &.{ "-C", ".git/other", "branch", "foreign" },
        &.{ "remote", "add", "-f", "other", ".git/other" },
        &.{ "branch", "local-base" },
        &.{ "branch", "-q", "--track", "local-one", "origin/one" },
        &.{ "branch", "-q", "--track", "local-two", "origin/two" },
        &.{ "branch", "-q", "--track", "local-foreign", "other/foreign" },
        &.{ "branch", "-q", "--track", "local-onbase", "local-base" },
        &.{ "checkout", "-q", "local-one" },
        &.{ "commit", "-q", "--allow-empty", "-m", "local-one-work" },
        &.{ "checkout", "-q", "local-foreign" },
        &.{ "commit", "-q", "--allow-empty", "-m", "local-foreign-work" },
    }) |args| try git.exec(io, args);
    inline for (.{
        &.{"--forked=origin/one"},
        &.{"--forked=origin/*"},
        &.{"--forked=local-base"},
        &.{ "--forked=origin/one", "--forked=other/foreign" },
        &.{ "--forked=local-base", "--forked=other/*" },
        &.{"--forked=*/*"},
        &.{ "--forked=origin/*", "--no-merged=origin/one" },
        &.{"--forked=origin"},
        &.{ "--forked=origin/*", "local-*" },
        &.{ "--forked=refs/remotes/origin/two", "-a" },
    }) |args| try compareWith(gpa, io, &git, .branch, args, "--format=%(refname:short)");

    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    git.report_failures = false;
    try expect.failure(error.GitFailed, git.exec(io, &.{ "branch", "--forked", "nope" }));
    try expect.equal(null, try filter.forkedPattern(arena_state.allocator(), io, &repo, "nope"));
    // a tag is neither a branch nor a remote-tracking one
    try git.exec(io, &.{ "tag", "v1" });
    try expect.failure(error.GitFailed, git.exec(io, &.{ "branch", "--forked", "v1" }));
    try expect.equal(null, try filter.forkedPattern(arena_state.allocator(), io, &repo, "v1"));
}

test "a listing goes on when the branch HEAD names is broken, as git's for-each-ref does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "branch", "side" });
    try compare(gpa, io, &git, .for_each_ref, &.{"--format=%(HEAD)|%(refname)"});
    // empty, as a power loss leaves a file, and then going round
    for ([_][]const u8{ "", "ref: refs/heads/main\n" }) |bytes| {
        try git.writeFile(io, ".git/refs/heads/main", bytes);
        try compare(gpa, io, &git, .for_each_ref, &.{"--format=%(HEAD)|%(refname)"});
    }
}

test "a listing collected twice holds what each filter lets through" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |name| {
        try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", name });
        try git.exec(io, &.{ "tag", name });
    }
    try git.exec(io, &.{ "branch", "old", "one" });
    const two = try oidOf(gpa, io, &git, "two");
    const three = try oidOf(gpa, io, &git, "three");
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);

    // The branches, whichever they reach, and then the tags `two` reaches.
    try expectCollected(gpa, io, &repo, &.{
        .{ .kinds = .{ .branches = true } },
        .{ .kinds = .{ .tags = true }, .merged = &.{two} },
    }, "refs/heads/main refs/heads/old refs/tags/one refs/tags/two ");
    try expectCollected(gpa, io, &repo, &.{
        .{ .kinds = .{ .branches = true } },
        .{ .kinds = .{ .tags = true }, .no_merged = &.{two} },
    }, "refs/heads/main refs/heads/old refs/tags/three ");
    // git tag --contains three, and then --contains two.
    try expectCollected(gpa, io, &repo, &.{
        .{ .kinds = .{ .tags = true }, .contains = &.{three}, .tag_walk = true },
        .{ .kinds = .{ .tags = true }, .contains = &.{two}, .tag_walk = true },
    }, "refs/tags/three refs/tags/three refs/tags/two ");
}

fn expectCollected(gpa: Allocator, io: Io, repo: *Repository, filters: []const filter.Filter, expected: []const u8) !void {
    var l = filter.Listing.init(gpa, io, repo, .{});
    defer l.deinit();
    for (filters) |each| try l.collect(each);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (l.items.items) |item| try names.print(gpa, "{s} ", .{item.name});
    try std.testing.expectEqualStrings(expected, names.items);
}

test "a commit at a shallow boundary has no parents in a listing, as git's for-each-ref shows it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "beside" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try git.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "merged", "side" });
    try git.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    const args = [_][]const u8{ "--sort=numparent", "--format=%(refname)|%(numparent)|%(parent)|%(*numparent)|%(*parent:short)" };
    try compare(gpa, io, &git, .for_each_ref, &args);
    const merged = try git.run(io, &.{ "rev-parse", "main" });
    defer gpa.free(merged);
    try git.writeFile(io, ".git/shallow", merged);
    try compare(gpa, io, &git, .for_each_ref, &args);
}
