//! `git sparse-checkout` as an operation: `set`, `add`, `reapply`,
//! `disable`, `init` and `list`.
//!
//! What each one leaves behind is what git's command leaves: the same
//! `info/sparse-checkout`, byte for byte; `core.sparseCheckout`,
//! `core.sparseCheckoutCone` and `index.sparse` in the worktree's own
//! `config.worktree`, with `extensions.worktreeConfig` turned on first and
//! `core.bare` and `core.worktree` moved out of the shared file as git moves
//! them; and an index whose `skip-worktree` bits, and a working tree whose
//! files, follow the new patterns. The order is git's too: the pattern file's
//! lock is taken, then the index's, the working tree is updated, the index is
//! written, and only then does the new pattern file replace the old one.
//!
//! Every operation reads the configuration again first, as git reads it
//! when a command starts, and writes through `Repository.writeConfig`, so
//! `Repository.configuration` says afterwards what the files say.

const ErrorNamespace = @This();
const index_mod = @import("../index/index.zig");
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const assert = aegis.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config_mod = @import("../config/config.zig");
const fs = @import("../fs/fs.zig");
const repo_mod = @import("../repo/repo.zig");
const sparse = @import("../patterns.zig").sparse;
const sparse_index = @import("../index/sparse_index.zig");
const worktree = @import("../checkout/checkout.zig");
const filter = @import("../checkout/filter.zig");
const Grants = @import("../repo/grants.zig").Grants;
const order = @import("../text.zig").order;

const Config = config_mod.Config;
const Repository = repo_mod.Repository;

/// Errors from a sparse-checkout operation.
pub const Error = error{
    /// The repository has no working tree to be sparse.
    NoWorkingTree,
    /// `add`, `reapply` and `list` need `core.sparseCheckout` to be on.
    NotSparse,
    /// `add` in cone mode found a pattern file that is not a cone, which
    /// git refuses rather than rewriting.
    NotACone,
    /// In cone mode a directory was given as a pattern: with a leading `/`
    /// or `!`, or holding one of `*?[]`. `skip_checks` lets it through.
    PatternNotADirectory,
    /// In cone mode a path names a file the index holds, which cannot be a
    /// directory to include. `skip_checks` lets it through.
    PathIsAFile,
    /// A path climbs out of the working tree with `..`.
    PathOutsideWorktree,
    /// `add` found no pattern file to add to.
    PatternFileMissing,
} || worktree.Error || sparse_index.Error || Config.SetError || config_mod.ParseError || config_mod.ValueError ||
    fs.LockError || fs.CommitError || sparse.Error || repo_mod.Error || repo_mod.Repository.WriteConfigError;

/// How an operation behaves. Each field is one of the command's options.
pub const Options = struct {
    /// `--cone` or `--no-cone`. `null` keeps the mode a sparse worktree
    /// already has, and picks cone mode for one that is not sparse yet,
    /// which is git's default since 2.37.
    cone: ?bool = null,
    /// `--sparse-index` or `--no-sparse-index`: whether `index.sparse` is
    /// set. `null` leaves it as it is.
    sparse_index: ?bool = null,
    /// `--skip-checks`: take cone-mode paths as they are given, even ones
    /// that look like patterns or name a file.
    skip_checks: bool = false,
    /// The filters a file that comes back is written through, and one that
    /// leaves is compared through. With none a required one is refused
    /// before any file is touched, with `error.UnsupportedAttribute`, and
    /// any other passed over. No hook runs here.
    grants: Grants,
    /// Where filters passed over or refused, and LFS files left as pointers,
    /// are reported.
    filter_report: ?*filter.Report = null,
};

/// What `disable` brings the files back with. The other options of the
/// command are not its.
pub const DisableOptions = struct {
    /// `Options.grants`: every file comes back.
    grants: Grants,
    /// `Options.filter_report`.
    filter_report: ?*filter.Report = null,
};

/// The three settings, as they apply to this worktree.
pub const Settings = struct {
    /// `core.sparseCheckout`.
    enabled: bool,
    /// `core.sparseCheckoutCone`.
    cone: bool,
    /// `index.sparse`.
    sparse_index: bool,
};

/// What an operation did to the working tree and the index.
pub const Outcome = struct {
    /// The working-tree update, or zeros when there was none to make.
    update: worktree.SparseOutcome = .{},
    /// Entries marked `skip-worktree` whose paths were on the disk anyway,
    /// which lose the mark before the update as they do at every index
    /// read git makes in a sparse worktree; the update then takes out the
    /// ones the patterns exclude and leaves the rest.
    unmarked: u32 = 0,
    /// Whether the index was written, which it is not in a repository
    /// whose index has never been written: there is nothing checked out to
    /// make sparse.
    index_written: bool = false,
};

/// The settings as the repository's files hold them now: the
/// configuration read again when a file changed, and asked.
pub fn settings(io: Io, repo: *Repository) Self.Error!Settings {
    _ = try repo.refreshConfig(io, .{});
    return settingsOf(repo.configuration());
}

/// Errors from `unmarkPresent`.
pub const UnmarkPresentError = sparse_index.ClearSkipFromPresentError || config_mod.ValueError;

/// What git does to each index it reads
/// (`clear_skip_worktree_from_present_files`): in a sparse checkout, an entry
/// marked `skip-worktree` whose file is on the disk after all is an entry
/// like any other, the index made full where a directory it holds whole is
/// there. Nothing without `core.sparseCheckout`, nor where
/// `sparse.expectFilesOutsideOfPatterns` says such files are meant to be
/// there. How many entries lost the mark. An operation that moves, removes
/// or writes files by the index's marks asks this first.
pub fn unmarkPresent(io: Io, repo: *Repository, index: *index_mod.Index) UnmarkPresentError!u32 {
    if (!try sparse_index.unmarksPresent(repo.configuration())) return 0;
    const wt = repo.workDirectory() orelse return 0;
    return sparse_index.clearSkipFromPresent(index.gpa, io, wt, index, repo.objectDatabase());
}

fn settingsOf(config: *const Config) Error!Settings {
    return .{
        .enabled = try config.getBool("core.sparsecheckout", false),
        .cone = try config.getBool("core.sparsecheckoutcone", false),
        .sparse_index = try config.getBool("index.sparse", false),
    };
}

/// `git sparse-checkout set`: replace the patterns with `patterns` and make
/// the working tree follow them.
///
/// In cone mode each pattern is a directory to include with everything
/// under it; with none, only the files at the root are included. Otherwise
/// each is a line of the pattern file, and with none the file is `/*` and
/// `!/*/`, which is the same root-only checkout.
///
/// The settings are recorded first, as git records them; an error after that
/// leaves the pattern file and the index as they were, and of the files, what
/// `worktree.engine.applySparse` says.
pub fn set(io: Io, repo: *Repository, patterns: []const []const u8, options: Options) Self.Error!Outcome {
    var op = try Op.init(io, repo, options);
    defer op.deinit();
    try op.updateModes(options);
    try op.sanitize(patterns, options);

    var arena_instance: std.heap.ArenaAllocator = .init(repo.allocator());
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const text = if (op.state.cone) blk: {
        var cone: sparse.Cone = .{ .fold = op.fold };
        defer cone.deinit(repo.allocator());
        for (patterns) |raw| {
            const dir = (try normalizeDirectory(arena, raw)) orelse continue;
            try cone.addRecursive(repo.allocator(), dir, .{ .arena = arena });
        }
        break :blk try renderCone(arena, &cone);
    } else blk: {
        const lines: []const []const u8 = if (patterns.len == 0) &.{ "/*", "!/*/" } else patterns;
        break :blk try renderLines(arena, lines);
    };
    return op.writePatternsAndUpdate(text);
}

/// `git sparse-checkout add`: include more.
///
/// In cone mode the directories are added to the cone already there; a
/// pattern file without the cone's shape is `error.NotACone`. Otherwise the
/// lines are appended to the file's own.
pub fn add(io: Io, repo: *Repository, patterns: []const []const u8, options: Options) Self.Error!Outcome {
    var op = try Op.init(io, repo, options);
    defer op.deinit();
    if (!op.state.enabled) return error.NotSparse;
    try op.sanitize(patterns, options);

    var arena_instance: std.heap.ArenaAllocator = .init(repo.allocator());
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const existing = (try fs.readFileAlloc(arena, io, repo.gitDirectory(), pattern_file, 1 << 24)) orelse
        return error.PatternFileMissing;

    const text = if (op.state.cone) blk: {
        var cone: sparse.Cone = .{ .fold = op.fold };
        defer cone.deinit(repo.allocator());
        for (patterns) |raw| {
            const dir = (try normalizeDirectory(arena, raw)) orelse continue;
            try cone.addRecursive(repo.allocator(), dir, .{ .arena = arena });
        }
        var old = (try sparse.Cone.parse(repo.allocator(), existing, .{ .arena = arena, .case_fold = op.fold })) orelse return error.NotACone;
        defer old.deinit(repo.allocator());
        // git keeps an old directory unless a new one above it is included
        // whole and another above it is a parent -- the second half of
        // which cannot hold for a directory at the top.
        var it = old.recursive.keyIterator();
        while (it.next()) |dir| {
            if (!hasAncestorIn(&cone, dir.*, .recursive) or !hasAncestorIn(&cone, dir.*, .parents)) {
                try cone.addRecursive(repo.allocator(), dir.*, .{ .arena = arena });
            }
        }
        break :blk try renderCone(arena, &cone);
    } else blk: {
        var lines: std.ArrayList([]const u8) = .empty;
        try existingLines(arena, existing, &lines);
        try lines.appendSlice(arena, patterns);
        break :blk try renderLines(arena, lines.items);
    };
    return op.writePatternsAndUpdate(text);
}

/// `git sparse-checkout reapply`: make the working tree follow the
/// patterns already there, after a merge or a checkout brought back files
/// they leave out.
pub fn reapply(io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    var op = try Op.init(io, repo, options);
    defer op.deinit();
    if (!op.state.enabled) return error.NotSparse;
    try op.updateModes(options);
    return op.updateWorkingTree(null);
}

/// `git sparse-checkout init`: turn sparse checkout on.
///
/// A pattern file already there is kept and applied. Without one the file
/// becomes `/*` and `!/*/` -- only the files at the root.
pub fn init(io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    var op = try Op.init(io, repo, options);
    defer op.deinit();
    try op.updateModes(options);
    if (try fs.statAt(io, repo.gitDirectory(), pattern_file)) |_| return op.updateWorkingTree(null);
    return op.writePatternsAndUpdate("/*\n!/*/\n");
}

/// `git sparse-checkout disable`: put every file back and turn sparse
/// checkout off. The pattern file is left where it is, as git leaves it.
/// Where a file's required filter cannot run, the worktree stays sparse.
pub fn disable(io: Io, repo: *Repository, options: DisableOptions) Self.Error!Outcome {
    var op = try Op.init(io, repo, .{
        .grants = options.grants,
        .filter_report = options.filter_report,
    });
    defer op.deinit();

    var everything = try sparse.Patterns.fromText(repo.allocator(), "/*\n", .{ .case_fold = op.fold });
    defer everything.deinit();
    op.state.sparse_index = false;
    const outcome = try op.updateWorkingTreeWith(&everything);
    try op.setConfig(.off);
    return outcome;
}

/// What `list` found: the directories of a cone, or the lines of a file
/// that is not one.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// Whether `entries` are cone directories rather than pattern lines.
    cone: bool,
    /// In cone mode the directories included whole, sorted, without a
    /// leading slash; otherwise the pattern lines in file order.
    entries: []const []const u8,

    /// Release the listing.
    pub fn deinit(l: *Listing) void {
        var arena = l.arena.promote(l.gpa);
        arena.deinit();
        l.* = undefined;
    }
};

/// `git sparse-checkout list`. A worktree whose pattern file is missing
/// lists nothing, which git reports with a warning rather than an error.
pub fn list(io: Io, repo: *Repository) Self.Error!Listing {
    var op = try Op.init(io, repo, .{ .grants = .none });
    defer op.deinit();
    if (!op.state.enabled) return error.NotSparse;

    var arena_instance: std.heap.ArenaAllocator = .init(repo.allocator());
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const text = (try fs.readFileAlloc(arena, io, repo.gitDirectory(), pattern_file, 1 << 24)) orelse "";

    var entries: std.ArrayList([]const u8) = .empty;
    var cone_listing = false;
    if (op.state.cone) {
        if (try sparse.Cone.parse(repo.allocator(), text, .{ .arena = arena, .case_fold = op.fold })) |parsed| {
            var cone = parsed;
            defer cone.deinit(repo.allocator());
            var it = cone.recursive.keyIterator();
            while (it.next()) |dir| try entries.append(arena, dir.*);
            order.bytes([]const u8, entries.items);
            cone_listing = true;
        }
    }
    if (!cone_listing) try existingLines(arena, text, &entries);
    return .{
        .gpa = repo.allocator(),
        .arena = arena_instance.state,
        .cone = cone_listing,
        .entries = entries.items,
    };
}

/// Where the patterns live, under the worktree's own git directory.
const pattern_file = "info/sparse-checkout";

/// The last value of `name` the shared file (and what it includes) gives,
/// borrowed from `config`.
fn sharedValue(config: *const Config, name: []const u8) ?[]const u8 {
    const split = config_mod.splitFullName(name) orelse return null;
    var found: ?[]const u8 = null;
    for (config.entries.items) |entry| {
        if (entry.level != .local) continue;
        if (!entry.matches(split.section, split.subsection, split.name)) continue;
        found = entry.value orelse "true";
    }
    return found;
}

/// One operation's view of the worktree: its settings, and the state git
/// keeps in globals while the command runs.
const Op = struct {
    repo: *Repository,
    io: Io,
    options: Options,
    state: Settings,
    fold: bool,

    fn init(io: Io, repo: *Repository, options: Options) Error!Op {
        if (repo.workDirectory() == null) return error.NoWorkingTree;
        _ = try repo.refreshConfig(io, .{});
        return .{
            .repo = repo,
            .io = io,
            .options = options,
            .state = try settingsOf(repo.configuration()),
            .fold = try repo.configuration().getBool("core.ignorecase", false),
        };
    }

    fn deinit(op: *Op) void {
        op.* = undefined;
    }

    /// git's `update_modes`: settle cone or not, record it where it was
    /// asked for or where sparse checkout was off, and record
    /// `index.sparse` where it was asked for.
    fn updateModes(op: *Op, options: Options) Error!void {
        const record = options.cone != null or !op.state.enabled;
        const cone = options.cone orelse (if (op.state.enabled) op.state.cone else true);
        op.state.enabled = true;
        op.state.cone = cone;
        if (record) try op.setConfig(if (cone) .cone else .patterns);
        if (options.sparse_index) |on| {
            try op.setWorktreeValues(&.{.{ .set = .{ .name = "index.sparse", .value = if (on) "true" else "false" } }});
            op.state.sparse_index = on;
        }
    }

    const Mode = enum { off, patterns, cone };

    /// git's `set_config`: the worktree gets its own configuration file,
    /// and the two settings go into it; turning sparse checkout off also
    /// turns the sparse index off.
    fn setConfig(op: *Op, mode: Mode) Error!void {
        const values: [3]Repository.ConfigEdit = .{
            .{ .set = .{ .name = "core.sparseCheckout", .value = if (mode != .off) "true" else "false" } },
            .{ .set = .{ .name = "core.sparseCheckoutCone", .value = if (mode == .cone) "true" else "false" } },
            .{ .set = .{ .name = "index.sparse", .value = "false" } },
        };
        try op.setWorktreeValues(if (mode == .off) &values else values[0..2]);
        if (mode == .off) op.state.sparse_index = false;
    }

    /// git's `init_worktree_config`: turn `extensions.worktreeConfig` on in
    /// the shared file, and move `core.bare = true` and `core.worktree` out
    /// of it into the main worktree's own file, where every other worktree
    /// stops seeing them.
    fn initWorktreeConfig(op: *Op) Error!void {
        const repo = op.repo;
        const io = op.io;
        if (repo.configuration().sources.worktree != null) return;
        // What the shared file says, kept before a write replaces the
        // configuration it is read from.
        // git_configset_get_bool: a value it cannot read dies.
        const bare = if (sharedValue(repo.configuration(), "core.bare")) |v| try config_mod.parseBool(v) else false;
        const core_worktree = if (sharedValue(repo.configuration(), "core.worktree")) |v| try repo.allocator().dupe(u8, v) else null;
        defer if (core_worktree) |v| repo.allocator().free(v);

        _ = try repo.writeConfig(io, .local, &.{.{ .set = .{ .name = "extensions.worktreeConfig", .value = "true" } }}, .{});
        if (!bare and core_worktree == null) return;
        var moved: [2]Repository.ConfigEdit = undefined;
        var unset: [2]Repository.ConfigEdit = undefined;
        var n: usize = 0;
        if (bare) {
            moved[n] = .{ .set = .{ .name = "core.bare", .value = "true" } };
            unset[n] = .{ .unset = .{ .name = "core.bare" } };
            n += 1;
        }
        if (core_worktree) |v| {
            moved[n] = .{ .set = .{ .name = "core.worktree", .value = v } };
            unset[n] = .{ .unset = .{ .name = "core.worktree" } };
            n += 1;
        }
        // The main worktree's own file is this repository's in the main
        // worktree, and one beside it from a linked one.
        if (repo.isLinkedWorktree())
            _ = try repo.writeConfigFile(io, repo.commonDirectory(), "config.worktree", moved[0..n])
        else
            _ = try repo.writeConfig(io, .worktree, moved[0..n], .{});
        _ = try repo.writeConfig(io, .local, unset[0..n], .{});
    }

    /// Set values in this worktree's `config.worktree`, writing them at
    /// once as git's `repo_config_set_worktree_gently` does.
    fn setWorktreeValues(op: *Op, values: []const Repository.ConfigEdit) Error!void {
        try op.initWorktreeConfig();
        _ = try op.repo.writeConfig(op.io, .worktree, values, .{});
    }

    /// Refuse, in cone mode, what cannot be a directory: git's
    /// `sanitize_paths`.
    fn sanitize(op: *Op, patterns: []const []const u8, options: Options) Error!void {
        if (options.skip_checks or patterns.len == 0) return;
        if (op.state.cone) {
            for (patterns) |p| {
                if (p.len > 0 and (p[0] == '/' or p[0] == '!')) return error.PatternNotADirectory;
                if (std.mem.findAny(u8, p, "*?[]") != null) return error.PatternNotADirectory;
            }
            var index = try op.repo.openIndex(op.io);
            defer index.deinit();
            for (patterns) |p| {
                const entry = index.find(p) orelse continue;
                if (entry.mode != .tree) return error.PathIsAFile;
            }
        }
    }

    /// git's `write_patterns_and_update`: hold the pattern file's lock
    /// across the working-tree update, and replace the file only once the
    /// update has succeeded.
    fn writePatternsAndUpdate(op: *Op, text: []const u8) Error!Outcome {
        const repo = op.repo;
        try makeInfoDir(op.io, repo);
        var buffer: [4096]u8 = undefined;
        var lock = try fs.LockFile.open(repo.allocator(), op.io, repo.gitDirectory(), .{ .sub_path = pattern_file, .buffer = &buffer }, .{ .shared = repo.sharedPermissions(), .sync = .none, .write_pid = repo.lockfilePid() });
        defer lock.deinit(op.io);

        var patterns = try sparse.Patterns.fromText(repo.allocator(), text, .{ .case_fold = op.fold, .cone = op.state.cone });
        defer patterns.deinit();
        const outcome = try op.updateWorkingTreeWith(&patterns);

        try lock.writeAll(text);
        try lock.commit(op.io);
        return outcome;
    }

    /// Apply the patterns in the pattern file, or `null` for them: git's
    /// `update_working_directory(NULL)`. A missing file is read as an empty
    /// one, which in cone mode is the cone of the files at the root, and the
    /// index is then written full, as git writes it.
    fn updateWorkingTree(op: *Op, patterns: ?*const sparse.Patterns) Error!Outcome {
        if (patterns) |p| return op.updateWorkingTreeWith(p);
        const gpa = op.repo.allocator();
        const reading: sparse.Patterns.LoadOptions = .{ .case_fold = op.fold, .cone = op.state.cone };
        var loaded = (try sparse.Patterns.load(gpa, op.io, op.repo.gitDirectory(), reading)) orelse empty: {
            op.state.sparse_index = false;
            break :empty try sparse.Patterns.fromText(gpa, "", reading);
        };
        defer loaded.deinit();
        return op.updateWorkingTreeWith(&loaded);
    }

    /// Take the index's lock, move the `skip-worktree` bits and the files,
    /// and write the index. An index that has never been written means
    /// nothing is checked out, and nothing is done.
    fn updateWorkingTreeWith(op: *Op, patterns: *const sparse.Patterns) Error!Outcome {
        const repo = op.repo;
        const io = op.io;
        if (try fs.statAt(io, repo.gitDirectory(), "index") == null) return .{};

        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        const index = &locked.index;
        const unmarked = try unmarkPresent(io, repo, index);

        var state = try repo.loadWorktree(io, .{ .filters = op.options.grants.filters });
        defer state.deinit(io);

        const update = try worktree.applySparse(repo.allocator(), io, repo.workDirectory().?, .{ .index = index, .db = repo.objectDatabase(), .patterns = patterns }, .{
            .rules = state.rules(),
            .programs = op.options.grants.programs,
            .filter_report = op.options.filter_report,
        });

        // git decides at every write whether the index may be sparse: sparse
        // checkout on, in cone mode, with `index.sparse`, and patterns that
        // really are a cone. Otherwise it is written full, and so is a
        // split one, which `collapse` leaves as it is.
        const may_collapse = op.state.enabled and op.state.cone and op.state.sparse_index and patterns.cone != null;
        if (!may_collapse or !try sparse_index.collapse(repo.allocator(), io, index, repo.objectDatabase(), patterns)) {
            try sparse_index.expand(repo.allocator(), io, index, repo.objectDatabase(), null);
        }
        try locked.commit(io);
        return .{ .update = update, .index_written = true, .unmarked = unmarked };
    }
};

fn makeInfoDir(io: Io, repo: *Repository) Error!void {
    repo.gitDirectory().createDirPath(io, "info") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
}

/// A cone-mode path as git reads it: trimmed, its trailing slashes taken
/// off, `.` and `..` resolved and repeated slashes folded, and one leading
/// slash dropped. `null` for a path that comes to nothing, which git skips.
fn normalizeDirectory(arena: Allocator, raw: []const u8) Error!?[]const u8 {
    var text = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    while (text.len > 0 and text[text.len - 1] == '/') text = text[0 .. text.len - 1];
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return error.PathOutsideWorktree;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    if (parts.items.len == 0) return null;
    const joined = try std.mem.join(arena, "/", parts.items);
    // A cone directory as `renderCone` writes it between slashes: no empty
    // component, and no slash at either end.
    assert.invariant(joined.len != 0, "a cone directory has a component");
    assert.invariant(joined[0] != '/', "a cone directory does not begin with a slash");
    assert.invariant(joined[joined.len - 1] != '/', "a cone directory does not end with a slash");
    assert.invariant(std.mem.find(u8, joined, "//") == null, "a cone directory has no empty component");
    return joined;
}

const Set = enum { recursive, parents };

/// Whether a directory above `dir` is in one of the cone's sets: git's
/// `hashmap_contains_parent`.
fn hasAncestorIn(cone: *const sparse.Cone, dir: []const u8, which: Set) bool {
    var end = dir.len;
    while (std.mem.findScalarLast(u8, dir[0..end], '/')) |slash| {
        end = slash;
        const found = switch (which) {
            .recursive => cone.isRecursive(dir[0..end]),
            .parents => cone.isParent(dir[0..end]),
        };
        if (found) return true;
    }
    return false;
}

/// The pattern file a cone is written as, which is git's
/// `write_cone_to_file`: the root lines, then each parent with the line
/// that keeps its subdirectories out, then each directory included whole,
/// each group sorted, and nothing that a directory above it already covers.
fn renderCone(arena: Allocator, cone: *const sparse.Cone) Allocator.Error![]const u8 {
    var parents: std.ArrayList([]const u8) = .empty;
    var pit = cone.parents.keyIterator();
    while (pit.next()) |dir| {
        if (cone.isRecursive(dir.*)) continue;
        if (hasAncestorIn(cone, dir.*, .recursive)) continue;
        try parents.append(arena, dir.*);
    }
    order.bytes([]const u8, parents.items);

    var recursive: std.ArrayList([]const u8) = .empty;
    var rit = cone.recursive.keyIterator();
    while (rit.next()) |dir| {
        if (hasAncestorIn(cone, dir.*, .recursive)) continue;
        try recursive.append(arena, dir.*);
    }
    order.bytes([]const u8, recursive.items);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "/*\n!/*/\n");
    for (dedupe(parents.items)) |dir| {
        const escaped = try escapeName(arena, dir);
        try out.print(arena, "/{s}/\n!/{s}/*/\n", .{ escaped, escaped });
    }
    for (dedupe(recursive.items)) |dir| {
        try out.print(arena, "/{s}/\n", .{try escapeName(arena, dir)});
    }
    return out.items;
}

/// A sorted list with equal neighbours taken out, which a set that folds
/// case cannot produce and one that does not can.
fn dedupe(items: [][]const u8) [][]const u8 {
    if (items.len == 0) return items;
    var kept: usize = 1;
    for (items[1..]) |item| {
        if (std.mem.eql(u8, item, items[kept - 1])) continue;
        items[kept] = item;
        kept += 1;
    }
    return items[0..kept];
}

/// A directory name with each glob character escaped, as git writes it.
fn escapeName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    return out.items;
}

/// Lines written one to a line, each ended with a newline.
fn renderLines(arena: Allocator, lines: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

/// The pattern lines of a file as git keeps them when it reads one:
/// comments and blank lines gone, trailing spaces trimmed.
fn existingLines(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, sparse.afterByteOrderMark(text), '\n');
    while (lines.next()) |raw| {
        if (lines.peek() == null and raw.len == 0) break;
        const line = sparse.trimPattern(raw);
        if (line.len == 0 or line[0] == '#') continue;
        try out.append(arena, line);
    }
}

//=========================================================================
// Tests
//
// Twin repositories: git runs the command in one and this runs it in the
// other, and what each leaves behind is compared -- the pattern file and
// both configuration files byte for byte, and `git ls-files -t`, `git
// status` and `git sparse-checkout list` as git prints them.
//
// The git these are held to is 2.45 or later. The command has changed in
// small ways since it arrived -- cone mode became the default in 2.37, the
// path checks and `--skip-checks` came after, and `init` stopped treating a
// branch with no commit specially -- and this follows the current release.
//=========================================================================

const testgit = @import("../testing/git.zig");

const Twin = struct {
    theirs: testgit.Repo,
    ours: testgit.Repo,

    fn init(comptime setup: fn (Io, *testgit.Repo) anyerror!void, gpa: Allocator, io: Io, extra: []const []const u8) !Twin {
        var theirs = try testgit.Repo.init(gpa, io, extra);
        errdefer theirs.deinit();
        try setup(io, &theirs);
        var ours = try testgit.Repo.init(gpa, io, extra);
        errdefer ours.deinit();
        try setup(io, &ours);
        return .{ .theirs = theirs, .ours = ours };
    }

    fn deinit(t: *Twin) void {
        t.theirs.deinit();
        t.ours.deinit();
        t.* = undefined;
    }

    /// Run `git sparse-checkout <args>` in theirs.
    fn git(t: *Twin, io: Io, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(t.theirs.gpa);
        try argv.append(t.theirs.gpa, "sparse-checkout");
        try argv.appendSlice(t.theirs.gpa, args);
        try t.theirs.exec(io, argv.items);
    }

    fn open(t: *Twin, io: Io) !Repository {
        return Repository.open(t.ours.gpa, io, t.ours.dir, .{});
    }

    /// Everything the two commands leave behind, compared.
    fn expectSame(t: *Twin, io: Io) !void {
        const gpa = t.ours.gpa;
        for ([_][]const u8{ ".git/info/sparse-checkout", ".git/config.worktree", ".git/config" }) |path| {
            const a = try t.theirs.readOptional(io, path);
            defer if (a) |bytes| gpa.free(bytes);
            const b = try t.ours.readOptional(io, path);
            defer if (b) |bytes| gpa.free(bytes);
            expectOptional(a, b) catch |err| {
                std.log.err("{s} differs", .{path});
                return err;
            };
        }
        const commands = [_][]const []const u8{
            &.{ "ls-files", "-t" },
            &.{ "status", "--porcelain", "--untracked-files=all" },
            &.{ "sparse-checkout", "list" },
        };
        // `list` fails outside a sparse worktree, on both sides alike.
        t.theirs.report_failures = false;
        t.ours.report_failures = false;
        defer t.theirs.report_failures = true;
        defer t.ours.report_failures = true;
        for (commands) |args| {
            const a = t.theirs.run(io, args) catch |err| switch (err) {
                error.GitFailed => null,
                else => |e| return e,
            };
            defer if (a) |bytes| gpa.free(bytes);
            const b = t.ours.run(io, args) catch |err| switch (err) {
                error.GitFailed => null,
                else => |e| return e,
            };
            defer if (b) |bytes| gpa.free(bytes);
            expectOptional(a, b) catch |err| {
                std.log.err("git {s} differs", .{args[0]});
                return err;
            };
        }
        const a = try listFiles(gpa, io, t.theirs.dir);
        defer gpa.free(a);
        const b = try listFiles(gpa, io, t.ours.dir);
        defer gpa.free(b);
        try std.testing.expectEqualStrings(a, b);
    }
};

fn expectOptional(a: ?[]const u8, b: ?[]const u8) !void {
    if (a == null or b == null) return expect.equal(a == null, b == null);
    try std.testing.expectEqualStrings(a.?, b.?);
}

/// Every file under the working tree outside `.git`, one path to a line,
/// sorted.
fn listFiles(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.path, ".git")) continue;
        if (entry.kind == .directory) continue;
        const path = try gpa.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try paths.append(gpa, path);
    }
    order.bytes([]u8, paths.items);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths.items) |p| {
        try out.appendSlice(gpa, p);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn setupTree(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{
        "top.txt",      "A/a.txt",   "A/B/b.txt", "A/B/C/c.txt",
        "D/d.txt",      "E/F/f.txt", "E/e.txt",   "g[1]/y.txt",
        "sp ace/z.txt",
    }) |path| try repo.writeFile(io, path, path);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
}

test "set, add, reapply and disable leave what git's own commands leave" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(setupTree, gpa, io, &.{});
    defer twin.deinit();

    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        const out = try set(io, &repo, &.{ "A/B", "E", "./D/../g[1]//" }, .{ .skip_checks = true, .grants = .none });
        try std.testing.expect(out.index_written);
        try std.testing.expect(out.update.skipped > 0);
    }
    // git's own checks refuse `g[1]` without --skip-checks, so git is told
    // to skip them too.
    try twin.git(io, &.{ "set", "--skip-checks", "A/B", "E", "./D/../g[1]//" });
    try twin.expectSame(io);

    try twin.git(io, &.{ "add", "D", "A/B/C" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try add(io, &repo, &.{ "D", "A/B/C" }, .{ .grants = .none });
    }
    try twin.expectSame(io);

    try twin.git(io, &.{ "set", "--no-cone", "A/*.txt", "!A/B/", "/sp ace/" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{ "A/*.txt", "!A/B/", "/sp ace/" }, .{ .cone = false, .grants = .none });
    }
    try twin.expectSame(io);

    try twin.git(io, &.{ "add", "/top.txt" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try add(io, &repo, &.{"/top.txt"}, .{ .grants = .none });
    }
    try twin.expectSame(io);

    try twin.git(io, &.{"reapply"});
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try reapply(io, &repo, .{ .grants = .none });
    }
    try twin.expectSame(io);

    try twin.git(io, &.{ "reapply", "--cone" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try reapply(io, &repo, .{ .cone = true, .grants = .none });
    }
    try twin.expectSame(io);

    try twin.git(io, &.{"disable"});
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        const out = try disable(io, &repo, .{ .grants = .none });
        try std.testing.expect(out.update.restored > 0);
    }
    try twin.expectSame(io);

    try twin.git(io, &.{ "init", "--no-sparse-index" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try init(io, &repo, .{ .sparse_index = false, .grants = .none });
    }
    try twin.expectSame(io);
}

test "reapply takes out an excluded file a checkout brought back, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Case = struct { cone: bool, sparse_index: bool };
    for ([_]Case{
        .{ .cone = true, .sparse_index = false },
        .{ .cone = false, .sparse_index = false },
        .{ .cone = true, .sparse_index = true },
    }) |case| {
        var twin = try Twin.init(setupTree, gpa, io, &.{});
        defer twin.deinit();
        const mode: []const u8 = if (case.cone) "--cone" else "--no-cone";
        const index_flag: []const u8 = if (case.sparse_index) "--sparse-index" else "--no-sparse-index";
        const patterns: []const []const u8 = if (case.cone) &.{"A"} else &.{ "/A/", "/E/", "!/E/e.txt" };
        for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |side| {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.appendSlice(gpa, &.{ "sparse-checkout", "set", mode, index_flag, "--" });
            try argv.appendSlice(gpa, patterns);
            try side.exec(io, argv.items);
            // A sparse index holds `D/` and `E/` rather than their files,
            // which a checkout's pathspec does not reach, so the files are
            // put back as they were committed.
            if (case.sparse_index) {
                for ([_][]const u8{ "D/d.txt", "E/e.txt" }) |path| try side.writeFile(io, path, path);
            } else {
                try side.exec(io, &.{ "checkout", "--ignore-skip-worktree-bits", "HEAD", "--", "D/d.txt", "E/e.txt" });
            }
        }
        try twin.git(io, &.{ "reapply", mode, index_flag });
        {
            var repo = try twin.open(io);
            defer repo.deinit(io);
            const out = try reapply(io, &repo, .{ .cone = case.cone, .sparse_index = case.sparse_index, .grants = .none });
            try expect.equal(@as(u32, 2), out.unmarked);
        }
        try twin.expectSame(io);
    }
}

test "reapply without a pattern file keeps what git keeps: the root's files in cone mode, nothing otherwise" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "--cone", "--no-sparse-index", "A" },
        &.{ "--cone", "--sparse-index", "A" },
        &.{ "--no-cone", "--no-sparse-index", "/A/" },
    }) |mode| {
        var twin = try Twin.init(setupTree, gpa, io, &.{});
        defer twin.deinit();
        for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |side| {
            try side.exec(io, &.{ "sparse-checkout", "set", mode[0], mode[1], mode[2] });
            try side.dir.deleteFile(io, ".git/info/sparse-checkout");
        }
        try twin.git(io, &.{"reapply"});
        {
            var repo = try twin.open(io);
            defer repo.deinit(io);
            _ = try reapply(io, &repo, .{ .grants = .none });
        }
        try twin.expectSame(io);
        const entries: []const []const u8 = &.{ "ls-files", "--sparse", "-t" };
        const theirs = try twin.theirs.run(io, entries);
        defer gpa.free(theirs);
        const ours = try twin.ours.run(io, entries);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "a pattern file with CRLF lines or a byte order mark is read as git reads it, a cone still a cone" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]struct { mode: []const u8, text: []const u8 }{
        .{ .mode = "--cone", .text = "/*\r\n!/*/\r\n/E/\r\n!/E/*/\r\n/E/F/\r\n" },
        .{ .mode = "--no-cone", .text = "/A/\r\n!/A/B/\r\n/top.txt\r\n" },
        .{ .mode = "--cone", .text = "\xef\xbb\xbf/*\n!/*/\n/E/\n" },
        .{ .mode = "--no-cone", .text = "\xef\xbb\xbf/A/\n!/A/B/\n" },
    }) |case| {
        var twin = try Twin.init(setupTree, gpa, io, &.{});
        defer twin.deinit();
        for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |side| {
            try side.exec(io, &.{ "sparse-checkout", "set", case.mode, "--", "D" });
            try side.writeFile(io, ".git/info/sparse-checkout", case.text);
        }
        try twin.git(io, &.{ "reapply", case.mode });
        {
            var repo = try twin.open(io);
            defer repo.deinit(io);
            _ = try reapply(io, &repo, .{ .cone = std.mem.eql(u8, case.mode, "--cone"), .grants = .none });
            // what `list` says is what git's says: the cone's directories
            var listing = try list(io, &repo);
            defer listing.deinit();
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (listing.entries) |entry| {
                try text.appendSlice(gpa, entry);
                try text.append(gpa, '\n');
            }
            const git_list = try twin.theirs.run(io, &.{ "sparse-checkout", "list" });
            defer gpa.free(git_list);
            try std.testing.expectEqualStrings(git_list, text.items);
        }
        try twin.expectSame(io);
    }
}

test "a list is git's list, in both modes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(setupTree, gpa, io, &.{});
    defer twin.deinit();

    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        try expect.failure(error.NotSparse, list(io, &repo));
        _ = try set(io, &repo, &.{ "E/F", "A" }, .{ .grants = .none });
        var listing = try list(io, &repo);
        defer listing.deinit();
        try std.testing.expect(listing.cone);
        try expect.equal(@as(usize, 2), listing.entries.len);
        try std.testing.expectEqualStrings("A", listing.entries[0]);
        try std.testing.expectEqualStrings("E/F", listing.entries[1]);
    }
    const git_list = try twin.ours.run(io, &.{ "sparse-checkout", "list" });
    defer gpa.free(git_list);
    try std.testing.expectEqualStrings("A\nE/F\n", git_list);

    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{ "/*", "!D/" }, .{ .cone = false, .grants = .none });
        var listing = try list(io, &repo);
        defer listing.deinit();
        try std.testing.expect(!listing.cone);
        try expect.equal(@as(usize, 2), listing.entries.len);
        try std.testing.expectEqualStrings("!D/", listing.entries[1]);
    }
    const git_patterns = try twin.ours.run(io, &.{ "sparse-checkout", "list" });
    defer gpa.free(git_patterns);
    try std.testing.expectEqualStrings("/*\n!D/\n", git_patterns);
}

test "a dirty file stays, and a file in the way is not written over" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(setupTree, gpa, io, &.{});
    defer twin.deinit();

    for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |r| {
        try r.writeFile(io, "D/d.txt", "changed and not staged\n");
    }
    try twin.git(io, &.{ "set", "A" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        const out = try set(io, &repo, &.{"A"}, .{ .grants = .none });
        try expect.equal(@as(u32, 1), out.update.kept_dirty);
    }
    try twin.expectSame(io);

    for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |r| {
        try r.writeFile(io, "E/e.txt", "an untracked file where a tracked one returns\n");
    }
    try twin.git(io, &.{ "add", "E" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        const out = try add(io, &repo, &.{"E"}, .{ .grants = .none });
        try expect.equal(@as(u32, 1), out.unmarked);
        try expect.equal(@as(u32, 0), out.update.already_present);
    }
    try twin.expectSame(io);
}

test "cone-mode paths that are patterns or files are refused unless checks are skipped" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo_git = try testgit.Repo.init(gpa, io, &.{});
    defer repo_git.deinit();
    try setupTree(io, &repo_git);

    var repo = try Repository.open(gpa, io, repo_git.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.NotSparse, add(io, &repo, &.{"A"}, .{ .grants = .none }));
    try expect.failure(error.PathIsAFile, set(io, &repo, &.{"top.txt"}, .{ .grants = .none }));
    try expect.failure(error.PatternNotADirectory, set(io, &repo, &.{"A*"}, .{ .grants = .none }));
    try expect.failure(error.PatternNotADirectory, set(io, &repo, &.{"/A"}, .{ .grants = .none }));
    try expect.failure(error.PatternNotADirectory, set(io, &repo, &.{"!A"}, .{ .grants = .none }));
    try expect.failure(error.PathOutsideWorktree, set(io, &repo, &.{"../A"}, .{ .grants = .none }));
    _ = try set(io, &repo, &.{"top.txt"}, .{ .skip_checks = true, .grants = .none });
    const text = try repo_git.readFile(io, ".git/info/sparse-checkout");
    defer gpa.free(text);
    try std.testing.expectEqualStrings("/*\n!/*/\n/top.txt/\n", text);
}

test "a branch with no commit gets the root-only patterns and no index" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(struct {
        fn setup(_: Io, _: *testgit.Repo) anyerror!void {}
    }.setup, gpa, io, &.{});
    defer twin.deinit();

    try twin.git(io, &.{"init"});
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        const out = try init(io, &repo, .{ .grants = .none });
        try std.testing.expect(!out.index_written);
    }
    try twin.expectSame(io);
}

test "a linked worktree gets its own patterns and its own configuration" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(struct {
        fn setup(i: Io, r: *testgit.Repo) anyerror!void {
            try setupTree(i, r);
            try r.exec(i, &.{ "worktree", "add", "-q", "linked" });
        }
    }.setup, gpa, io, &.{});
    defer twin.deinit();

    try twin.theirs.exec(io, &.{ "-C", "linked", "sparse-checkout", "set", "A" });
    {
        var linked = try twin.ours.dir.openDir(io, "linked", .{ .iterate = true });
        defer linked.close(io);
        var repo = try Repository.open(gpa, io, linked, .{});
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{"A"}, .{ .grants = .none });
    }
    for ([_][]const u8{
        ".git/config",
        ".git/config.worktree",
        ".git/worktrees/linked/config.worktree",
        ".git/worktrees/linked/info/sparse-checkout",
        ".git/info/sparse-checkout",
    }) |path| {
        const a = try twin.theirs.readOptional(io, path);
        defer if (a) |bytes| gpa.free(bytes);
        const b = try twin.ours.readOptional(io, path);
        defer if (b) |bytes| gpa.free(bytes);
        expectOptional(a, b) catch |err| {
            std.log.err("{s} differs", .{path});
            return err;
        };
    }
    const a = try twin.theirs.run(io, &.{ "-C", "linked", "ls-files", "-t" });
    defer gpa.free(a);
    const b = try twin.ours.run(io, &.{ "-C", "linked", "ls-files", "-t" });
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "a bare repository's core.bare moves where git moves it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(struct {
        fn setup(i: Io, r: *testgit.Repo) anyerror!void {
            try r.exec(i, &.{ "worktree", "add", "-q", "--orphan", "-b", "main", "linked" });
            try r.writeFile(i, "linked/A/a.txt", "a\n");
            try r.writeFile(i, "linked/top.txt", "top\n");
            try r.exec(i, &.{ "-C", "linked", "add", "-A" });
            try r.exec(i, &.{ "-C", "linked", "commit", "-q", "-m", "one" });
        }
    }.setup, gpa, io, &.{"--bare"});
    defer twin.deinit();

    try twin.theirs.exec(io, &.{ "-C", "linked", "sparse-checkout", "set", "--cone" });
    {
        var linked = try twin.ours.dir.openDir(io, "linked", .{ .iterate = true });
        defer linked.close(io);
        var repo = try Repository.open(gpa, io, linked, .{});
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{}, .{ .cone = true, .grants = .none });
    }
    for ([_][]const u8{ "config", "config.worktree", "worktrees/linked/config.worktree" }) |path| {
        const a = try twin.theirs.readOptional(io, path);
        defer if (a) |bytes| gpa.free(bytes);
        const b = try twin.ours.readOptional(io, path);
        defer if (b) |bytes| gpa.free(bytes);
        expectOptional(a, b) catch |err| {
            std.log.err("{s} differs", .{path});
            return err;
        };
    }
}

/// The two indexes entry for entry, leaving out the stat of a file that is
/// in the working tree, which each side took from its own disk.
fn expectSameIndex(gpa: Allocator, io: Io, t: *Twin) !void {
    const a_bytes = try t.theirs.readFile(io, ".git/index");
    defer gpa.free(a_bytes);
    const b_bytes = try t.ours.readFile(io, ".git/index");
    defer gpa.free(b_bytes);
    var a = try index_mod.Index.parse(gpa, .sha1, a_bytes);
    defer a.deinit();
    var b = try index_mod.Index.parse(gpa, .sha1, b_bytes);
    defer b.deinit();
    try expect.equal(a.sparse, b.sparse);
    try expect.equal(a.entries.items.len, b.entries.items.len);
    for (a.entries.items, b.entries.items) |x, y| {
        errdefer std.log.err("at {s}", .{x.path});
        try std.testing.expectEqualStrings(x.path, y.path);
        try std.testing.expect(x.oid.eql(y.oid));
        try expect.equal(x.mode, y.mode);
        try expect.equal(x.skip_worktree, y.skip_worktree);
        if (x.skip_worktree) try expect.equal(x.stat, y.stat);
    }
    try expect.equal(a.cache_tree != null, b.cache_tree != null);
}

test "a sparse index is written where git writes one, and made full where git makes it full" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var twin = try Twin.init(setupTree, gpa, io, &.{});
    defer twin.deinit();

    try twin.git(io, &.{ "set", "--sparse-index", "A/B" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{"A/B"}, .{ .sparse_index = true, .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);
    try twin.ours.exec(io, &.{ "fsck", "--no-progress" });

    try twin.git(io, &.{ "add", "D", "E/F" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try add(io, &repo, &.{ "D", "E/F" }, .{ .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);

    try twin.git(io, &.{ "set", "A" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try set(io, &repo, &.{"A"}, .{ .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);

    try twin.git(io, &.{ "reapply", "--no-sparse-index" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try reapply(io, &repo, .{ .sparse_index = false, .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);

    try twin.git(io, &.{ "reapply", "--sparse-index" });
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try reapply(io, &repo, .{ .sparse_index = true, .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);

    try twin.git(io, &.{"disable"});
    {
        var repo = try twin.open(io);
        defer repo.deinit(io);
        _ = try disable(io, &repo, .{ .grants = .none });
    }
    try twin.expectSame(io);
    try expectSameIndex(gpa, io, &twin);
    try twin.ours.exec(io, &.{ "fsck", "--no-progress" });
}

test "a split index stays full under index.sparse, and sparse checkout moves the files, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Case = struct { split: ?[]const u8, sparse: bool };
    for ([_]Case{
        // Whole on the disk, to be split at the next write.
        .{ .split = "true", .sparse = false },
        // Split on the disk already, and kept so.
        .{ .split = null, .sparse = false },
        // Split on the disk, and whole again at the next write.
        .{ .split = "false", .sparse = true },
    }) |case| {
        var twin = try Twin.init(setupTree, gpa, io, &.{});
        defer twin.deinit();
        for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |side| {
            const on_disk = if (case.split) |value| std.mem.eql(u8, value, "false") else true;
            if (on_disk) try side.exec(io, &.{ "update-index", "--split-index" });
            if (case.split) |value| try side.setConfig(io, "core.splitIndex", value);
            try side.setConfig(io, "index.sparse", "true");
        }
        // git 2.56.1 splits a sparse index in the first case, and cannot read
        // what it wrote, so there it is asked for a full one.
        const splits = if (case.split) |value| std.mem.eql(u8, value, "true") else false;
        if (splits) {
            try twin.theirs.exec(io, &.{ "-c", "core.splitIndex=false", "-c", "index.sparse=false", "sparse-checkout", "set", "A" });
        } else try twin.git(io, &.{ "set", "A" });
        {
            var repo = try twin.open(io);
            defer repo.deinit(io);
            _ = try set(io, &repo, &.{"A"}, .{ .grants = .none });
            var index = try repo.openIndex(io);
            defer index.deinit();
            try std.testing.expectEqual(case.sparse, index.sparse);
        }
        // Nor may the commands below write one.
        if (splits) for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |side| try side.setConfig(io, "index.sparse", "false");
        try twin.expectSame(io);
        const entries: []const []const u8 = &.{ "ls-files", "--sparse", "-t" };
        const theirs = try twin.theirs.run(io, entries);
        defer gpa.free(theirs);
        const ours = try twin.ours.run(io, entries);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
        const status = try twin.ours.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try std.testing.expectEqualStrings("", status);
    }
}
