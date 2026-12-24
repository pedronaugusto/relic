//! What `state.zig` draws, made on a disk by the real git and copied for
//! relic, and the steps a person types to make it again.
//!
//! A twin is a directory with the working tree in `work` and the person's
//! own files in `outside`, which links lead to, so neither side reaches the
//! other's. Each step is written into the script by the function that takes
//! it: what a failure prints is what was done.
//!
//! git's process starts are what a case costs. The three commits and every
//! blob go through one `fast-import`, the index through one `update-index`,
//! and what every case shares (the repository `git init` makes, the
//! submodule in each state it is met in) is made once for the test and
//! copied.

const std = @import("std");
const testgit = @import("../git.zig");
const suite = @import("../helpers.zig");
const hash = @import("../../hash/hash.zig");
const Grants = @import("../../repo/grants.zig").Grants;
const drawn = @import("state.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const State = drawn.State;

/// The files of the outside directory: the names the working tree's own
/// files have below a directory, so one written or removed through a link
/// is one of these.
const outside_files = [_][2][]const u8{ .{ "b", "outb\n" }, .{ "f", "outf\n" }, .{ "p", "outp\n" } };

/// The steps taken so far, as a person types them.
pub const Script = struct {
    arena: Allocator,
    text: std.ArrayList(u8) = .empty,
    /// The directories made, so each is made once.
    directories: std.StringHashMapUnmanaged(void) = .empty,

    pub fn step(s: *Script, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try s.text.print(s.arena, fmt ++ "\n", args);
    }

    /// `git` with `args`, each quoted where the shell would take it apart.
    pub fn git(s: *Script, args: []const []const u8) Allocator.Error!void {
        try s.text.appendSlice(s.arena, "git");
        for (args) |arg| {
            const plain = arg.len != 0 and std.mem.findAny(u8, arg, " *'\"[]\\$") == null;
            if (plain) try s.text.print(s.arena, " {s}", .{arg}) else try s.text.print(s.arena, " '{s}'", .{arg});
        }
        try s.text.append(s.arena, '\n');
    }

    fn directory(s: *Script, path: []const u8) Allocator.Error!void {
        const made = try s.directories.getOrPut(s.arena, path);
        if (!made.found_existing) try s.step("mkdir -p {s}", .{path});
    }

    /// `bytes` into the file at `path`.
    fn file(s: *Script, path: []const u8, bytes: []const u8, executable: bool) Allocator.Error!void {
        if (std.Io.Dir.path.dirnamePosix(path)) |parent| try s.directory(parent);
        try s.text.appendSlice(s.arena, "printf '");
        for (bytes) |byte| switch (byte) {
            '\n' => try s.text.appendSlice(s.arena, "\\n"),
            '\r' => try s.text.appendSlice(s.arena, "\\r"),
            '\t' => try s.text.appendSlice(s.arena, "\\t"),
            0x80...0xff => try s.text.print(s.arena, "\\{o:0>3}", .{byte}),
            else => try s.text.append(s.arena, byte),
        };
        try s.text.print(s.arena, "' > {s}\n", .{path});
        if (executable) try s.step("chmod +x {s}", .{path});
    }
};

/// A repository of one side of the comparison.
pub const Twin = struct {
    /// Holds `work` and `outside`.
    tmp: std.testing.TmpDir,
    /// The harness's git, in `work`. Its `deinit` is not called: `tmp` is
    /// this twin's.
    repo: testgit.Repo,
    /// The paths its index marks assume-unchanged, the case's.
    marked: []const []const u8 = &.{},

    pub fn deinit(t: *Twin, io: Io) void {
        t.repo.dir.close(io);
        t.tmp.cleanup();
        t.* = undefined;
    }

    /// Reads `marked` again, after an operation that may have dropped a
    /// mark or the path that had it.
    pub fn readMarks(t: *Twin, arena: Allocator, io: Io) !void {
        const listed = try t.repo.run(io, &.{ "ls-files", "-v" });
        defer t.repo.gpa.free(listed);
        var marked: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, listed, '\n');
        // `h <path>`, the letter small where the mark is.
        while (it.next()) |line| if (std.ascii.isLower(line[0])) try marked.append(arena, try arena.dupe(u8, line[2..]));
        t.marked = marked.items;
    }

    /// Has the index know the files' times where `state` says so. A path
    /// marked assume-unchanged has them always: git looks at them and never
    /// at what the file holds, so a mark set on a path nobody looked at says
    /// that the file changed, and no command a person types leaves one. The
    /// marks are off while the times are read, which passes over a path that
    /// has one, and set again after. `marks_set` says whether they are there
    /// now.
    fn refresh(t: *Twin, arena: Allocator, io: Io, state: *const State, marks_set: bool, script: ?*Script) !void {
        if (!state.refreshed and t.marked.len == 0) return;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ "update-index", "-q", "--unmerged" });
        if (marks_set and t.marked.len != 0) {
            try argv.append(arena, "--no-assume-unchanged");
            try argv.appendSlice(arena, t.marked);
        }
        try argv.append(arena, "--refresh");
        if (t.marked.len != 0) {
            try argv.append(arena, "--assume-unchanged");
            try argv.appendSlice(arena, t.marked);
        }
        try t.repo.exec(io, argv.items);
        if (script) |s| try s.git(argv.items);
    }

    /// Run git here, which is to succeed, and write it into `script`.
    fn exec(t: *Twin, io: Io, script: *Script, args: []const []const u8) !void {
        try t.repo.exec(io, args);
        try script.git(args);
    }
};

/// What the cases of one test share. Everything it keeps is on the page
/// allocator: a case's own allocator ends with the case.
pub const Bench = struct {
    home: std.testing.TmpDir,
    /// git's environment, relic's filter programs' too.
    env: std.process.Environ.Map,
    formats: []const testgit.RefFormat,
    /// A twin with nothing in it yet, for each ref format.
    fresh: std.EnumArray(testgit.RefFormat, ?std.testing.TmpDir),
    /// The submodule, a directory for each of `Checkout`.
    submodule: std.testing.TmpDir,
    /// The names of the submodule's commits: the recorded one, the next.
    names: [2][40]u8,

    const kept = std.heap.page_allocator;
    const Checkout = enum { recorded, moved, staged, nested };

    /// Made where it stays: twins point at its environment.
    pub fn init(b: *Bench, io: Io) !void {
        b.formats = try testgit.refFormats(kept, io);
        b.home = std.testing.tmpDir(.{});
        errdefer b.home.cleanup();
        const home = try b.home.dir.realPathFileAlloc(io, ".", kept);
        defer kept.free(home);
        b.env = try testgit.isolatedEnviron(kept, home);
        errdefer b.env.deinit();
        b.fresh = .initFill(null);
        b.submodule = std.testing.tmpDir(.{ .iterate = true });
        errdefer b.submodule.cleanup();
        try b.makeSubmodule(io);
    }

    pub fn deinit(b: *Bench) void {
        b.submodule.cleanup();
        for (&b.fresh.values) |*made| if (made.*) |*tmp| tmp.cleanup();
        b.env.deinit();
        b.home.cleanup();
        b.* = undefined;
    }

    pub fn commits(b: *const Bench) drawn.Commits {
        return .{ .recorded = &b.names[0], .next = &b.names[1] };
    }

    /// What relic may run: the filter, and no hook.
    pub fn grants(b: *const Bench) Grants {
        return .{ .programs = .{ .environ = &b.env }, .hooks = null, .filters = .configured };
    }

    /// The harness's git in `dir` of `tmp`, on the caller's allocator.
    fn gitIn(b: *Bench, gpa: Allocator, tmp: std.testing.TmpDir, dir: Io.Dir) testgit.Repo {
        return .{ .gpa = gpa, .tmp = tmp, .dir = dir, .environ = &b.env };
    }

    /// The submodule at two commits `main` has, and copies of it at a
    /// commit of its own, with a staged change, and with a repository
    /// inside. `submodule_steps` is the same by hand.
    fn makeSubmodule(b: *Bench, io: Io) !void {
        var dirs: std.EnumArray(Checkout, Io.Dir) = .initUndefined();
        var opened: usize = 0;
        defer for (dirs.values[0..opened]) |dir| dir.close(io);
        for (&dirs.values, std.enums.values(Checkout)) |*dir, which| {
            dir.* = try b.submodule.dir.createDirPathOpen(io, @tagName(which), .{ .open_options = .{ .iterate = true } });
            opened += 1;
        }
        const recorded = dirs.get(.recorded);
        var git = b.gitIn(kept, b.submodule, recorded);
        try git.exec(io, &.{ "init", "-q", "-b", "main", "." });
        for (&b.names, [_][]const u8{ "sub1\n", "sub2\n" }, [_][]const u8{ "one", "two" }) |*name, bytes, message| {
            try git.writeFile(io, "f", bytes);
            try git.exec(io, &.{ "add", "f" });
            try git.exec(io, &.{ "commit", "-q", "-m", message });
            const said = try git.line(io, &.{ "rev-parse", "HEAD" });
            defer kept.free(said);
            if (said.len != name.len) return error.NotACommit;
            name.* = said[0..40].*;
        }
        try git.exec(io, &.{ "checkout", "-q", "--detach", "HEAD~1" });
        for ([_]Checkout{ .moved, .staged, .nested }) |which| {
            const dir = dirs.get(which);
            try testgit.copyTree(kept, io, recorded, dir);
            git = b.gitIn(kept, b.submodule, dir);
            switch (which) {
                .recorded => unreachable, // unreachable: not among the three
                .moved => {
                    try git.writeFile(io, "f", "sub3\n");
                    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "three" });
                },
                .staged => {
                    try git.writeFile(io, "f", "subs\n");
                    try git.exec(io, &.{ "add", "f" });
                },
                .nested => {
                    var inner = try dir.createDirPathOpen(io, "n", .{ .open_options = .{ .iterate = true } });
                    defer inner.close(io);
                    git = b.gitIn(kept, b.submodule, inner);
                    try git.exec(io, &.{ "init", "-q", "-b", "main", "." });
                    try git.writeFile(io, "g", "subg\n");
                    try git.exec(io, &.{ "add", "g" });
                    try git.exec(io, &.{ "commit", "-q", "-m", "inner" });
                },
            }
        }
    }

    /// The directory every case of `format` starts from.
    fn freshIn(b: *Bench, io: Io, format: testgit.RefFormat) !Io.Dir {
        if (b.fresh.get(format)) |made| return made.dir;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for (outside_files) |file| {
            try tmp.dir.createDirPath(io, "outside");
            var path: [16]u8 = undefined;
            try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&path, "outside/{s}", .{file[0]}), .data = file[1] });
        }
        var work = try tmp.dir.createDirPathOpen(io, "work", .{ .open_options = .{ .iterate = true } });
        defer work.close(io);
        var git = b.gitIn(kept, tmp, work);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(kept);
        try argv.appendSlice(kept, &.{ "init", "-q", "-b", "main" });
        try argv.appendSlice(kept, format.initArgs());
        try argv.append(kept, ".");
        try git.exec(io, argv.items);
        const clean = try testgit.fixtureCommand(kept, suite.path(.process_fixture), "lower");
        defer kept.free(clean);
        const smudge = try testgit.fixtureCommand(kept, suite.path(.process_fixture), "upper");
        defer kept.free(smudge);
        try git.configure(io, &.{
            // The commits' dates are years old. A log that expired would
            // take their names, which is a gc doing as it is told.
            .{ .set = .{ .name = "gc.reflogExpire", .value = "never" } },
            .{ .set = .{ .name = "gc.reflogExpireUnreachable", .value = "never" } },
            .{ .set = .{ .name = "filter.case.clean", .value = clean } },
            .{ .set = .{ .name = "filter.case.smudge", .value = smudge } },
        });
        b.fresh.set(format, tmp);
        return tmp.dir;
    }

    /// A copy of the twin at `from`.
    fn copied(b: *Bench, gpa: Allocator, io: Io, from: Io.Dir) !Twin {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try testgit.copyTree(gpa, io, from, tmp.dir);
        const work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
        return .{ .tmp = tmp, .repo = b.gitIn(gpa, tmp, work) };
    }

    /// `twin` again, its index knowing the copies' times where `state` says
    /// so.
    pub fn again(b: *Bench, arena: Allocator, io: Io, state: *const State, twin: *const Twin) !Twin {
        var out = try b.copied(arena, io, twin.tmp.dir);
        errdefer out.deinit(io);
        out.marked = twin.marked;
        try out.refresh(arena, io, state, true, null);
        return out;
    }

    /// The repository `state` says, and its steps in `script`.
    pub fn make(b: *Bench, gpa: Allocator, io: Io, state: *const State, script: *Script) !Twin {
        const arena = script.arena;
        try firstSteps(state, script);
        var twin = try b.copied(gpa, io, try b.freshIn(io, state.format));
        errdefer twin.deinit(io);
        const git = &twin.repo;
        try configure(git, io, state, script);

        const rules = try state.rules(arena);
        if (rules.len != 0) {
            try git.writeFile(io, ".git/info/exclude", rules);
            try script.file(".git/info/exclude", rules, false);
        }

        const stream = try importStream(arena, state, b.commits());
        gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream));
        try script.step("git fast-import --quiet --done <<'END'\n{s}END", .{stream});

        const index = try indexInfo(arena, state, b.commits());
        if (index.len == 0) {
            try twin.exec(io, script, &.{ "read-tree", "--empty" });
        } else {
            gpa.free(try git.runInput(io, &.{ "update-index", "--index-info" }, index));
            try script.step("git update-index --index-info <<'END'\n{s}END", .{index});
        }
        // `runInput` does not say how git ended.
        try git.dir.access(io, ".git/index", .{});

        switch (state.settings.sparse) {
            .none => {},
            .cone, .cone_expecting_files => try twin.exec(io, script, &.{ "sparse-checkout", "set", "--cone", "--no-sparse-index", "d" }),
            .cone_sparse_index => try twin.exec(io, script, &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "d" }),
        }
        // A sparse checkout writes what its patterns bring in; the disk is
        // what the state says and nothing else.
        for (try state.disk(arena, b.commits())) |put| switch (put) {
            .entry => |entry| try putEntry(git, io, entry, script),
            .directory => |path| {
                try git.dir.createDirPath(io, path);
                try script.directory(path);
            },
            .submodule => try b.putSubmodule(gpa, io, state, &twin, script),
        };

        var marked: std.ArrayList([]const u8) = .empty;
        for (drawn.places) |place| {
            const at = state.at(place);
            if (at.index == .intended) try twin.exec(io, script, &.{ "add", "-N", "-f", "--sparse", "--", place.path() });
            if (at.assumed) if (try state.indexPath(arena, place)) |path| try marked.append(arena, path);
        }
        twin.marked = marked.items;
        if (state.settings.head_link) {
            try git.dir.deleteFile(io, ".git/HEAD");
            try git.dir.symLink(io, "refs/heads/main", ".git/HEAD", .{});
            try script.step("ln -sf refs/heads/main .git/HEAD", .{});
        }
        try twin.refresh(arena, io, state, false, script);
        return twin;
    }

    /// The submodule's working tree, and its git directory where `state`
    /// has it.
    fn putSubmodule(b: *Bench, gpa: Allocator, io: Io, state: *const State, twin: *Twin, script: *Script) !void {
        const work = twin.repo.dir;
        const at = state.submodule.at;
        try work.createDirPath(io, "s");
        if (at == .files_only) {
            try twin.repo.writeFile(io, "s/l", "subl\n");
            return script.file("s/l", "subl\n", false);
        }
        try script.directory("s");
        if (!at.populated()) return;

        const which: Checkout = switch (at) {
            .moved => .moved,
            .staged => .staged,
            .nested => .nested,
            else => .recorded,
        };
        var from = try b.submodule.dir.openDir(io, @tagName(which), .{ .iterate = true });
        defer from.close(io);
        var to = try work.openDir(io, "s", .{ .iterate = true });
        defer to.close(io);
        try testgit.copyTree(gpa, io, from, to);
        try script.step("{s}", .{submodule_steps});
        switch (at) {
            .moved => try script.step("(cd s && printf 'sub3\\n' > f && git commit -q -a -m three)", .{}),
            .staged => try script.step("(cd s && printf 'subs\\n' > f && git add f)", .{}),
            .nested => try script.step("git init -q -b main s/n && (cd s/n && printf 'subg\\n' > g && git add g && git commit -q -m inner)", .{}),
            .changed => {
                try twin.repo.writeFile(io, "s/f", "subx\n");
                try script.file("s/f", "subx\n", false);
            },
            .untracked => {
                try twin.repo.writeFile(io, "s/u", "subu\n");
                try script.file("s/u", "subu\n", false);
            },
            .recorded, .not_cloned, .files_only => {},
        }
        if (!state.submodule.absorbed) return;
        try work.createDirPath(io, ".git/modules");
        try Io.Dir.rename(work, "s/.git", work, ".git/modules/s", io);
        try twin.repo.writeFile(io, "s/.git", "gitdir: ../.git/modules/s\n");
        const config = try twin.repo.readFile(io, ".git/modules/s/config");
        defer gpa.free(config);
        const placed = try std.mem.concat(gpa, u8, &.{ config, "[core]\n\tworktree = ../../../s\n" });
        defer gpa.free(placed);
        try twin.repo.writeFile(io, ".git/modules/s/config", placed);
        try script.step("mkdir -p .git/modules && mv s/.git .git/modules/s && echo 'gitdir: ../.git/modules/s' > s/.git && git config --file .git/modules/s/config core.worktree ../../../s", .{});
    }
};

/// `Bench.makeSubmodule`'s first checkout, by hand.
const submodule_steps =
    \\git init -q -b main s
    \\(cd s && printf 'sub1\n' > f && git add f && git commit -q -m one)
    \\(cd s && printf 'sub2\n' > f && git add f && git commit -q -m two)
    \\(cd s && git checkout -q --detach HEAD~1)
;

/// What the harness and `Bench.freshIn` set up before a case, by hand.
fn firstSteps(state: *const State, script: *Script) !void {
    try script.step("export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_DATE='{0d} +0000' GIT_COMMITTER_DATE='{0d} +0000'", .{testgit.fixture_date});
    try script.step("export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.com", .{});
    if (state.leadsOutside()) for (outside_files) |file| {
        var path: [16]u8 = undefined;
        try script.file(try std.mem.print(&path, "outside/{s}", .{file[0]}), file[1], false);
    };
    try script.step("git init -q -b main{s} work && cd work", .{if (state.format == .reftable) " --ref-format=reftable" else ""});
}

/// The settings `state` drew, in the repository's own configuration.
fn configure(git: *testgit.Repo, io: Io, state: *const State, script: *Script) !void {
    const settings = &state.settings;
    if (settings.attributes == .filter) try script.step("git config filter.case.clean 'tr A-Z a-z' && git config filter.case.smudge 'tr a-z A-Z'", .{});
    const all = [_]struct { bool, []const u8, []const u8 }{
        .{ settings.ignore_case, "core.ignoreCase", "true" },
        .{ settings.modes_ignored, "core.fileMode", "false" },
        .{ settings.index == .split, "core.splitIndex", "true" },
        .{ settings.index == .unhashed, "index.skipHash", "true" },
        .{ settings.sparse == .cone_expecting_files, "sparse.expectFilesOutsideOfPatterns", "true" },
        .{ state.usesSubmodule(), "submodule.s.url", "./s" },
        .{ state.usesSubmodule(), "submodule.s.active", "true" },
    };
    for (all) |setting| {
        const wanted, const name, const value = setting;
        if (!wanted) continue;
        try git.setConfig(io, name, value);
        try script.git(&.{ "config", name, value });
    }
}

/// The two branches and the commit they grew from, and a blob for each
/// content only the index has.
fn importStream(arena: Allocator, state: *const State, commits: drawn.Commits) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const trees = [_][]const drawn.Entry{ try state.tree(arena, commits, .base), try state.tree(arena, commits, .head), try state.tree(arena, commits, .target) };
    for (try state.index(arena, commits)) |staged| if (staged.entry.mode != .gitlink and !isIn(&trees, staged.entry.bytes)) {
        try out.print(arena, "blob\ndata {d}\n{s}\n", .{ staged.entry.bytes.len, staged.entry.bytes });
    };
    const made = [_]struct { drawn.Side, []const u8, ?usize }{
        .{ .base, "main", null },
        .{ .head, "main", 1 },
        .{ .target, "topic", if (state.ahead) 2 else 1 },
    };
    for (made, 1..) |commit, mark| {
        const side, const branch, const parent = commit;
        const message = @tagName(side);
        try out.print(arena, "commit refs/heads/{s}\nmark :{d}\ncommitter Fixture <fixture@example.com> {d} +0000\ndata {d}\n{s}\n", .{ branch, mark, testgit.fixture_date, message.len + 1, message });
        if (parent) |from| try out.print(arena, "from :{d}\n", .{from});
        try out.appendSlice(arena, "deleteall\n");
        for (try state.tree(arena, commits, side)) |entry| {
            if (entry.mode == .gitlink) {
                try out.print(arena, "M 160000 {s} {s}\n", .{ entry.bytes, entry.path });
            } else try out.print(arena, "M {o:0>6} inline {s}\ndata {d}\n{s}\n", .{ entry.mode.raw(), entry.path, entry.bytes.len, entry.bytes });
        }
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, "done\n");
    return out.items;
}

fn isIn(trees: []const []const drawn.Entry, bytes: []const u8) bool {
    for (trees) |tree| for (tree) |entry| if (std.mem.eql(u8, entry.bytes, bytes)) return true;
    return false;
}

/// The index's entries as `update-index --index-info` reads them.
fn indexInfo(arena: Allocator, state: *const State, commits: drawn.Commits) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try state.index(arena, commits)) |staged| {
        const entry = staged.entry;
        var hex: [hash.max_hex_len]u8 = undefined;
        const name = if (entry.mode == .gitlink) entry.bytes else blobName(entry.bytes, &hex);
        try out.print(arena, "{o:0>6} {s} {d}\t{s}\n", .{ entry.mode.raw(), name, staged.stage, entry.path });
    }
    return out.items;
}

/// The object name of a blob of `bytes`, written into `hex`.
pub fn blobName(bytes: []const u8, hex: *[hash.max_hex_len]u8) []const u8 {
    const oid = hash.Hasher.object(.sha1, "blob", bytes);
    return oid.hex(hex);
}

/// `entry` on the disk, whatever stood there.
fn putEntry(git: *testgit.Repo, io: Io, entry: drawn.Entry, script: *Script) !void {
    if (entry.mode == .symlink) {
        if (std.Io.Dir.path.dirnamePosix(entry.path)) |parent| {
            try git.dir.createDirPath(io, parent);
            try script.directory(parent);
        }
        try git.dir.symLink(io, entry.bytes, entry.path, .{});
        return script.step("ln -s {s} {s}", .{ entry.bytes, entry.path });
    }
    try git.writeFile(io, entry.path, entry.bytes);
    if (entry.mode == .exec) try git.dir.setFilePermissions(io, entry.path, .executable_file, .{});
    try script.file(entry.path, entry.bytes, entry.mode == .exec);
}
