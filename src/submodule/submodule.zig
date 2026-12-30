//! Submodules: repositories a superproject records by commit, at a path,
//! with `.gitmodules` saying what each is called and where it comes from.
//!
//! What is on the disk, measured against git rather than read from a
//! document: a submodule's repository lives in the superproject's git
//! directory at `modules/<name>`, and its working tree holds a `.git` file
//! whose only line is `gitdir: ` and the path to that directory relative to
//! the file. The repository's own configuration says `core.worktree`,
//! relative the other way. A submodule of a submodule nests the same way
//! inside its parent's repository: `modules/<outer>/modules/<inner>`. A
//! linked worktree of the superproject has a git directory of its own,
//! `worktrees/<id>`, so a submodule checked out there is a clone of its own
//! under `worktrees/<id>/modules/<name>`. A submodule cloned before any of
//! that existed has its `.git` directory in its working tree, and
//! `absorbGitDirs` moves it to where it belongs.
//!
//! Names and paths come from `.gitmodules`, which arrives in a tree, so both
//! are checked before either becomes a filesystem path: the name against
//! git's rule for names, the path against every rule `safe_path` holds, and
//! each component of the path for a symbolic link, which git refuses since
//! the fix for a symlink that pointed a submodule's checkout into `.git`.
//!
//! This is the half that needs no network. A submodule whose repository is
//! nowhere on the disk, and a commit its repository does not have, both
//! need a fetch; `UpdateOptions.transport` is where one plugs in, and
//! without one each is a named error rather than a guess. Nothing here
//! starts a process unless the caller hands in `program.Programs` and the
//! repository's own configuration names a `!command` update.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.submodule.<name>`.
const gitmodules = @import("../config/gitmodules.zig");
const gitlink = @import("../discover.zig").gitlink;
const discover = @import("../discover.zig");
const gitfile = @import("../discover.zig").gitfile;

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb = @import("../odb/odb.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const safe_path = @import("../names.zig").path;
const index_mod = @import("../index/index.zig");
const config_mod = @import("../config/config.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const program = @import("../process.zig").program;
const filter = @import("../checkout/filter.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Through = @import("../repo/grants.zig").Filters;
const pathspec_mod = @import("../patterns.zig").pathspec;
const remote_mod = @import("../wire.zig").remote;
const url_mod = @import("../wire.zig").url;
const promisors = @import("../wire.zig").promisors;
const three_way = @import("../merge/three_way.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const branch_mod = @import("../commit/branch.zig");
const merging = @import("../commit/merging.zig");
const merge = @import("../merge/merge.zig");
const message = @import("../object/message.zig");
const signing_mod = @import("../object/signing.zig");
const rebase_mod = @import("../rebase/rebase.zig");
const lent_runner = @import("lent_runner.zig");
const hooks_mod = @import("../hooks.zig");
const head_mod = @import("../repo/head.zig");
const under_way = @import("../repo/under_way.zig");
const warning = @import("../report.zig").warning;
const gitdate = @import("../text.zig").date;

const Oid = hash.Oid;
const Index = index_mod.Index;
const Repository = repo_mod.Repository;
const Gitmodules = gitmodules.Gitmodules;

/// How deep submodules may nest inside submodules before a recursive
/// operation stops.
pub const max_depth: u32 = 32;

/// Errors from submodule operations.
pub const Error = error{
    /// A gitlink in the index, or the path given to `setUrl` or
    /// `setBranch`, with no `.gitmodules` section naming it.
    /// `Refusal.path` says which.
    NoSubmoduleMapping,
    /// No url for the submodule in the configuration or in `.gitmodules`.
    MissingUrl,
    /// A url `gitmodules.checkUrl` refuses. `Refusal.setting` holds it.
    DisallowedUrl,
    /// A submodule path whose component is a symbolic link.
    SymlinkInPath,
    /// `modules/<name>` would lie inside another submodule's repository —
    /// `a` and `a/hooks` — and share its files.
    GitDirInsideGitDir,
    /// The submodule has changes this operation would throw away: its
    /// `HEAD` moved, content modified, untracked files, or a gitlink change
    /// staged in the superproject. `force` is what discards them.
    /// `Refusal.setting` names the file where one stood in the way.
    LocalModifications,
    /// `merge` or `rebase` with no `UpdateOptions.merge` or `.rebasing` to
    /// run it with. The setting names it.
    UnsupportedUpdate,
    /// A `merge` update stopped with conflicts in the submodule: git's
    /// "Unable to merge '<commit>' in submodule path". The setting names
    /// the commit; the merge waits there to be concluded.
    MergeStopped,
    /// A `rebase` update stopped in the submodule: git's "Unable to rebase
    /// '<commit>' in submodule path". The setting names the commit; the
    /// rebase waits there to be continued.
    RebaseStopped,
    /// A `!command` update, and no `Programs` to run it with.
    UpdateCommandRefused,
    /// The `!command` update exited with a failure.
    UpdateCommandFailed,
    /// `submodule.<name>.update` in the configuration is not a strategy.
    InvalidUpdate,
    /// `submodule.<name>.ignore` or `diff.ignoreSubmodules` is not `none`,
    /// `untracked`, `dirty` or `all`.
    InvalidIgnore,
    /// No repository for the submodule anywhere on the disk, and no
    /// `Transport` to clone one: a clone is what is missing.
    NotCloned,
    /// The recorded commit is not in the submodule's repository, and no
    /// `Transport` brought it: a fetch is what is missing.
    CommitMissing,
    /// The submodule's `HEAD` names no commit, so there is no revision to
    /// move from.
    NoCurrentRevision,
    /// The submodule's `.git` directory has worktrees of its own, which
    /// moving it would break.
    SubmoduleHasWorktrees,
    /// `modules/<name>` is already there, so a `.git` directory cannot move
    /// into it, nor a submodule be cloned there unless `Placing.reuse` says
    /// to take what is there.
    GitDirExists,
    /// A submodule nested deeper than `max_depth`.
    NestingTooDeep,
    /// `.gitmodules` is unmerged in the index, so it cannot be edited.
    GitmodulesUnmerged,
    /// The superproject has no working tree.
    BareRepository,
    /// Under `extensions.submodulePathConfig`, no `submodule.<name>.gitdir`
    /// names the submodule's repository, or none of git's defaults for one
    /// passes its check. `Refusal.setting` names the setting.
    NoSubmoduleGitDir,
    /// The `Transport` failed; it says why.
    TransportFailed,
    /// Under `UpdateOptions.init`, the submodule's path holds something
    /// before it is cloned: git's "directory not empty", which keeps a
    /// clone from landing beside files already there. So is something put
    /// there while the clone ran, a `.git` in any update; the refusal's
    /// setting is its name. In an add, a clone
    /// with no index has files beside its `.git`, which a checkout could
    /// replace; the refusal's setting is one of them.
    DirectoryNotEmpty,
    /// `branch --recurse-submodules` without `submodule.propagateBranches`.
    BranchesNotPropagated,
    /// `UpdateOptions.remote` with `fetch`, and no `Transport` to fetch
    /// with: a fetch is what is missing.
    NotFetched,
    /// Under `UpdateOptions.remote`, or for `Placing.branch`, the submodule
    /// has no remote-tracking branch to take: git's "Unable to find <ref>
    /// revision in submodule path". `Refusal.setting` names the ref.
    NoRemoteRevision,
    /// `submodule.<name>.branch` is `.`, the superproject's own branch,
    /// and the superproject is on none: git's "branch configured to
    /// inherit branch from superproject, but the superproject is not on
    /// any branch".
    NoSuperprojectBranch,
    /// `submodule.fetchJobs` is not a number, or is below zero.
    InvalidFetchJobs,
    /// `UpdateOptions.hooks` without `UpdateOptions.programs`: a hook is
    /// a program.
    ProgramsNotGranted,
} || hooks_mod.InitError || branch_mod.Error || merging.Error || rebase_mod.Error || pathspec_mod.Error || repo_mod.Error || Repository.LoadFiltersError || worktree.Error || gitmodules.ParseError || url_mod.RelativeError ||
    Repository.WriteConfigError || refs_mod.TransactionError || program.Error || gitlink.Error ||
    Io.Dir.RealPathError || Io.Dir.RenameError || Io.Dir.DeleteTreeError;

/// The filters one submodule's files go through. The drivers are released
/// before what they borrow.
pub const Filters = struct {
    pub const Error = ErrorNamespace.Error;

    drivers: filter.Drivers,
    /// What the drivers borrow, released after them.
    held: ?*Held = null,

    /// A resource the loader made for the drivers: a node its owner
    /// embeds, found again from the node by `@fieldParentPtr`.
    pub const Held = struct {
        vtable: *const VTable,

        pub const VTable = struct {
            release: *const fn (held: *Held, io: Io) void,
        };

        pub fn release(h: *Held, io: Io) void {
            h.vtable.release(h, io);
        }
    };

    pub fn deinit(f: *Filters, io: Io) void {
        f.drivers.deinit(io);
        if (f.held) |held| held.release(io);
        f.* = undefined;
    }
};

/// What loads a repository's filters where its configuration alone does
/// not say them, a native format's: a node its owner embeds, found again
/// from the node by `@fieldParentPtr`. An operation takes one for the
/// repositories it opens itself: the submodules it goes into, or the one a
/// push checks its branch out in.
pub const FilterLoader = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// The filters of `repo`, whose default remote is `remote`. Both
        /// outlive them.
        load: *const fn (loader: *const FilterLoader, gpa: Allocator, io: Io, repo: *Repository, remote: []const u8) Repository.LoadFiltersError!Filters,
    };

    pub fn load(l: *const FilterLoader, gpa: Allocator, io: Io, repo: *Repository, remote: []const u8) Repository.LoadFiltersError!Filters {
        return l.vtable.load(l, gpa, io, repo, remote);
    }
};

/// Which filters a repository an operation opens itself has.
pub const FilterSource = union(enum) {
    /// None. A path under a required one is refused; any other filter is
    /// passed over.
    none,
    /// The drivers that repository's configuration names.
    configured,
    /// What this loads for it.
    loader: *const FilterLoader,
};

/// The filters of `repo`, a repository an operation opened itself, as
/// `source` says, or `null` for `.none`. What they borrow is in `arena`.
pub fn loadFilters(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, source: FilterSource) Error!?Filters {
    return switch (source) {
        .none => null,
        .configured => .{ .drivers = try repo.loadFilters(io, .{}) },
        .loader => |loader| try loader.load(gpa, io, repo, try defaultRemote(arena, io, repo)),
    };
}

/// Where a refusal says which submodule and which setting, without
/// allocating.
pub const Refusal = struct {
    path_buffer: [512]u8 = undefined,
    path_len: usize = 0,
    setting_buffer: [512]u8 = undefined,
    setting_len: usize = 0,

    /// The submodule's path, from the top superproject. Empty when nothing
    /// was refused.
    pub fn path(r: *const Refusal) []const u8 {
        return r.path_buffer[0..r.path_len];
    }

    /// The setting or value that decided, when one did.
    pub fn setting(r: *const Refusal) []const u8 {
        return r.setting_buffer[0..r.setting_len];
    }

    /// Say which submodule was refused and which setting decided, each cut
    /// to what there is room for.
    pub fn set(r: *Refusal, p: []const u8, s: []const u8) void {
        r.path_len = @min(p.len, r.path_buffer.len);
        @memcpy(r.path_buffer[0..r.path_len], p[0..r.path_len]);
        r.setting_len = @min(s.len, r.setting_buffer.len);
        @memcpy(r.setting_buffer[0..r.setting_len], s[0..r.setting_len]);
    }
};

fn refuse(refusal: ?*Refusal, path: []const u8, setting: []const u8, err: Error) Error {
    if (refusal) |r| r.set(path, setting);
    return err;
}

//=========================================================================
// .gitmodules and the list of submodules
//=========================================================================

/// Read `.gitmodules` from where git reads it: the working tree's file; or,
/// when there is none, the blob the index records; or, when the index
/// records none, the one in `HEAD`'s tree. While the index holds the file
/// unmerged git reads none of it, and neither does this.
pub fn loadGitmodules(gpa: Allocator, io: Io, repo: *Repository, index: *const Index) Self.Error!Gitmodules {
    if (isUnmerged(index, ".gitmodules")) return .empty(gpa);
    if (repo.workDirectory()) |wt| {
        const text = fs.readFileAlloc(gpa, io, wt, ".gitmodules", 1 << 24) catch |err| switch (err) {
            error.IsDir => null,
            else => |e| return e,
        };
        if (text) |bytes| {
            defer gpa.free(bytes);
            return Gitmodules.parse(gpa, bytes);
        }
    }
    const blob: ?Oid = if (index.find(".gitmodules")) |entry| entry.oid else blk: {
        const tree = (try repo.headTree(io)) orelse break :blk null;
        const found = try repo.objectDatabase().read(io, tree);
        defer repo.objectDatabase().allocator().free(found.bytes);
        const parsed: object.Tree = .parse(repo.objectFormat(), found.bytes);
        const entry = (try parsed.find(".gitmodules")) orelse break :blk null;
        break :blk entry.oid;
    };
    const oid = blob orelse return .empty(gpa);
    const found = try repo.objectDatabase().read(io, oid);
    defer repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .blob) return error.UnexpectedObjectType;
    return Gitmodules.parse(gpa, found.bytes);
}

fn isUnmerged(index: *const Index, path: []const u8) bool {
    return index.findStage(path, 1) != null or index.findStage(path, 2) != null or
        index.findStage(path, 3) != null;
}

/// One gitlink in the index.
pub const Entry = struct {
    /// Relative to the superproject's working tree. Owned by the listing.
    path: []const u8,
    /// The commit the index records, or `null` while the path is unmerged.
    recorded: ?Oid,
    /// The `.gitmodules` section naming the path, or `null` when none does.
    /// Borrowed from the listing.
    module: ?*const gitmodules.Submodule,

    /// The submodule's name, when `.gitmodules` gives it one.
    pub fn name(e: Entry) ?[]const u8 {
        return if (e.module) |m| m.name else null;
    }
};

/// Every gitlink in an index, in index order, each path once.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    entries: []Entry,
    gitmodules: Gitmodules,

    /// Release the listing.
    pub fn deinit(l: *Listing) void {
        l.gitmodules.deinit();
        var arena = l.arena.promote(l.gpa);
        arena.deinit();
        l.* = undefined;
    }

    /// The entry at `path`, or `null`.
    pub fn find(l: *const Listing, path: []const u8) ?*const Entry {
        for (l.entries) |*entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }
};

/// The gitlinks `index` holds, with the `.gitmodules` section for each.
///
/// `paths` narrows the list the way a pathspec does: each is a submodule's
/// path or a directory above some. `null` lists every one.
pub fn list(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    index: *const Index,
    paths: ?[]const []const u8,
) Self.Error!Listing {
    var modules = try loadGitmodules(gpa, io, repo, index);
    errdefer modules.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var entries: std.ArrayList(Entry) = .empty;
    for (index.entries.items) |entry| {
        if (entry.mode != .gitlink) continue;
        if (!selected(paths, entry.path)) continue;
        if (entries.items.len > 0 and std.mem.eql(u8, entries.items[entries.items.len - 1].path, entry.path)) {
            if (entry.stage != 0) entries.items[entries.items.len - 1].recorded = null;
            continue;
        }
        try entries.append(arena, .{
            .path = try arena.dupe(u8, entry.path),
            .recorded = if (entry.stage == 0) entry.oid else null,
            .module = null,
        });
    }
    for (entries.items) |*entry| entry.module = modules.byPath(entry.path);
    return .{ .gpa = gpa, .arena = arena_instance.state, .entries = entries.items, .gitmodules = modules };
}

fn selected(paths: ?[]const []const u8, path: []const u8) bool {
    const wanted = paths orelse return true;
    for (wanted) |raw| {
        const p = std.mem.trimEnd(u8, raw, "/");
        if (p.len == 0 or std.mem.eql(u8, p, ".")) return true;
        if (std.mem.eql(u8, p, path)) return true;
        if (std.mem.startsWith(u8, path, p) and path.len > p.len and path[p.len] == '/') return true;
    }
    return false;
}

//=========================================================================
// Settings
//=========================================================================

fn configKey(arena: Allocator, name: []const u8, variable: []const u8) Allocator.Error![]const u8 {
    return arena.print("submodule.{s}.{s}", .{ name, variable });
}

/// A configuration value with its quotes and escapes undone, or `null`.
fn configString(arena: Allocator, config: *const config_mod.Config, key: []const u8) Error!?[]const u8 {
    const value = config.get(key) orelse return null;
    const copy = try arena.dupe(u8, value);
    return copy;
}

/// Whether git counts the submodule as active: `submodule.<name>.active`
/// when it is set, else whether `submodule.active`'s pathspecs match its
/// path when those are set, else whether `submodule.<name>.url` is.
pub fn isActive(arena: Allocator, repo: *Repository, name: []const u8, path: []const u8) Self.Error!bool {
    const active_key = try configKey(arena, name, "active");
    if (repo.configuration().find(active_key) != null) return repo.configuration().getBool(active_key, false);
    const specs = try repo.configuration().all("submodule.active");
    defer repo.configuration().gpa.free(specs);
    if (specs.len > 0) {
        // git reads `submodule.active` as pathspecs: a path, a directory above it or a glob,
        // with `:(exclude)`, `:!` and `:^` taking matches away.
        var parsed = try pathspec_mod.parse(arena, specs);
        defer parsed.deinit();
        return parsed.matches(path);
    }
    return repo.configuration().get(try configKey(arena, name, "url")) != null;
}

/// The remote git resolves a relative url against, and fetches from when
/// none is named: the current branch's `branch.<name>.remote`, else the
/// only remote when there is one, else `origin`.
pub fn defaultRemote(arena: Allocator, io: Io, repo: *Repository) Error![]const u8 {
    if (try repo.refStore().currentBranch(arena, io)) |branch| {
        const key = try arena.print("branch.{s}.remote", .{branch});
        if (try configString(arena, repo.configuration(), key)) |remote| return remote;
    }
    return remote_mod.fallback(repo.configuration());
}

/// The remote of the submodule `sub` that git fetches a commit from and
/// sets the url of: git's `get_default_remote_submodule`, the first remote
/// whose url is `module`'s in `.gitmodules` (a relative one resolved
/// against the superproject's), once the submodule's `url.<base>.insteadOf`
/// has rewritten it, as git 2.56 rewrites it before comparing; else
/// `defaultRemote`.
fn moduleRemote(arena: Allocator, io: Io, repo: *Repository, sub: *Repository, module: *const gitmodules.Submodule) Error![]const u8 {
    const raw = module.url orelse return defaultRemote(arena, io, sub);
    const url = if (gitmodules.isRelativeUrl(raw)) try url_mod.relative(arena, try superprojectUrl(arena, io, repo), raw, null) else raw;
    const config = sub.configuration();
    const wanted = try remote_mod.rewrite(arena, config, url, .fetch) orelse url;
    for (try remote_mod.names(arena, config)) |name| {
        for (try remote_mod.resetList(arena, config, try arena.print("remote.{s}.url", .{name}))) |configured| {
            const each = try remote_mod.rewrite(arena, config, configured, .fetch) orelse configured;
            if (std.mem.eql(u8, each, wanted)) return name;
        }
    }
    return defaultRemote(arena, io, sub);
}

/// What a relative url is resolved against: the default remote's url, or,
/// when it has none, the superproject's own working tree — git's "this
/// repository is its own authoritative upstream".
fn superprojectUrl(arena: Allocator, io: Io, repo: *Repository) Error![]const u8 {
    const remote = try defaultRemote(arena, io, repo);
    const key = try arena.print("remote.{s}.url", .{remote});
    if (try configString(arena, repo.configuration(), key)) |url| {
        if (url.len > 0) return url;
    }
    return try fs.realPathAlloc(arena, io, repo.workDirectory() orelse return error.BareRepository, ".");
}

/// `../` for every component of `path`, which is what a url relative to a
/// relative superproject url needs in front of it from inside the
/// submodule.
fn upPath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const components = std.mem.count(u8, std.mem.trimEnd(u8, path, "/"), "/") + 1;
    const out = try arena.alloc(u8, components * 3);
    for (0..components) |i| @memcpy(out[i * 3 ..][0..3], "../");
    return out;
}

/// The submodule's url as its superproject's configuration should hold it:
/// the configured one, or `.gitmodules`' resolved against the
/// superproject's.
fn resolvedUrl(
    arena: Allocator,
    io: Io,
    repo: *Repository,
    module: *const gitmodules.Submodule,
    display: []const u8,
    refusal: ?*Refusal,
) Error![]const u8 {
    if (try configString(arena, repo.configuration(), try configKey(arena, module.name, "url"))) |url| return url;
    return moduleUrl(arena, io, repo, module, null, display, refusal);
}

/// `.gitmodules`' url for the module, checked, and resolved against the
/// superproject's own when it is relative.
fn moduleUrl(
    arena: Allocator,
    io: Io,
    repo: *Repository,
    module: *const gitmodules.Submodule,
    up_path: ?[]const u8,
    display: []const u8,
    refusal: ?*Refusal,
) Error![]const u8 {
    const url = module.url orelse return refuse(refusal, display, "", error.MissingUrl);
    if (!try gitmodules.checkUrl(arena, url)) return refuse(refusal, display, url, error.DisallowedUrl);
    if (!gitmodules.isRelativeUrl(url)) return url;
    const base = try superprojectUrl(arena, io, repo);
    return url_mod.relative(arena, base, url, up_path) catch |err| switch (err) {
        error.CannotStripComponent => refuse(refusal, display, url, error.CannotStripComponent),
        else => |e| e,
    };
}

/// A submodule's path and the url it is given.
pub const PathUrl = struct { path: []const u8, url: []const u8 };

/// Settings for the superproject's `.git/config`, written together when
/// the operation is done: `writeConfig` reads the file again under its lock
/// and applies only these, so what another process wrote meanwhile stays,
/// and the repository publishes what the file then says.
const LocalEdits = struct {
    arena: Allocator,
    edits: std.ArrayList(Repository.ConfigEdit) = .empty,

    fn set(e: *LocalEdits, key: []const u8, value: []const u8) Error!void {
        try e.edits.append(e.arena, .{ .set = .{ .name = try e.arena.dupe(u8, key), .value = try e.arena.dupe(u8, value) } });
    }

    fn commit(e: *LocalEdits, io: Io, repo: *Repository) Error!void {
        if (e.edits.items.len != 0) _ = try repo.writeConfig(io, .local, e.edits.items, .{});
        e.edits.clearRetainingCapacity();
    }
};

/// Set or, with `null`, remove `core.worktree` in the `config` of the
/// submodule repository in `dir`, with `repo`'s permissions.
fn setCoreWorktree(io: Io, repo: *const Repository, dir: Io.Dir, value: ?[]const u8) Error!void {
    const edit: Repository.ConfigEdit = if (value) |v| .{ .set = .{ .name = "core.worktree", .value = v } } else .{ .unset = .{ .name = "core.worktree" } };
    _ = try repo.writeConfigFile(io, dir, "config", &.{edit});
}

//=========================================================================
// Layout
//=========================================================================

/// Point a working tree and a git directory at each other, the way git's
/// `connect_work_tree_and_git_dir` does: `gitdir: <relative>` in the
/// working tree's `.git` file, and `core.worktree` relative the other way.
fn connect(
    arena: Allocator,
    io: Io,
    repo: *const Repository,
    work: Io.Dir,
    work_abs: []const u8,
    git_dir: Io.Dir,
    git_dir_abs: []const u8,
) Error!void {
    const to_git_dir = try gitfile.relativePath(arena, git_dir_abs, work_abs);
    // `gitfile.target` refuses a `.git` file with no path in it.
    aegis.assert.invariant(to_git_dir.len != 0, "the work tree and its git directory are two directories, so one is a path from the other");
    try gitfile.write(io, work, to_git_dir, repo.settings().hide_dot_files);
    try setCoreWorktree(io, repo, git_dir, try gitfile.relativePath(arena, work_abs, git_dir_abs));
}

/// Refuse a path that must never become a filesystem path, and one with a
/// symbolic link for any component, which is git's
/// `validate_submodule_path`.
fn validatePath(io: Io, wt: Io.Dir, path: []const u8, display: []const u8, refusal: ?*Refusal, protect: safe_path.Protect) Error!void {
    var refused: safe_path.Refusal = undefined;
    _ = safe_path.checked(path, .{ .use = .worktree, .protect = protect, .refusal = &refused }) catch
        return refuse(refusal, display, @tagName(refused.reason), error.UnsafePath);
    var end: usize = 0;
    while (end <= path.len) : (end += 1) {
        if (end < path.len and path[end] != '/') continue;
        if (try fs.statAt(io, wt, path[0..end])) |found| {
            if (found.kind == .sym_link) return refuse(refusal, display, path[0..end], error.SymlinkInPath);
        }
    }
}

/// Refuse a name whose `modules/<name>` would lie inside the repository of
/// another name, which is git's `validate_submodule_git_dir`.
fn validateGitDir(arena: Allocator, io: Io, git_dir: Io.Dir, name: []const u8, display: []const u8, refusal: ?*Refusal) Error!void {
    for (name, 0..) |c, i| {
        if (c != '/' and c != '\\') continue;
        const prefix = try arena.print("modules/{s}", .{name[0..i]});
        var dir = git_dir.openDir(io, prefix, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer dir.close(io);
        if (try discover.directory.isGitDirectory(io, dir)) return refuse(refusal, display, prefix, error.GitDirInsideGitDir);
    }
}

/// What a submodule of `repo` is opened with where its directory is known:
/// `given`, or the person's configuration `repo` was opened with, which
/// every git command run in a submodule reads again.
fn openOptions(repo: *const Repository, given: ?Repository.OpenOptions) Repository.OpenOptions {
    var options = given orelse Repository.OpenOptions{ .user_config = repo.configuration().sources };
    options.discover = false;
    return options;
}

/// Open the repository whose working tree is `path` in `repo`'s.
fn openSubmodule(gpa: Allocator, io: Io, repo: *Repository, path: []const u8, given: ?Repository.OpenOptions) Error!Repository {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var dir = try disk_names.openDir(io, wt, path, .{});
    defer dir.close(io);
    return Repository.open(gpa, io, dir, openOptions(repo, given));
}

/// Open the repository of a submodule of `repo` in its own directory
/// `module_dir`, with no working tree: the `core.worktree` it carries names
/// one that need not be there yet, or any more.
fn openModule(gpa: Allocator, io: Io, repo: *const Repository, module_dir: Io.Dir, given: ?Repository.OpenOptions) Error!Repository {
    var options = openOptions(repo, given);
    options.core_worktree = .ignored;
    return Repository.open(gpa, io, module_dir, options);
}

/// The repository of the submodule `name` at `path`, as git's
/// `repo_submodule_init` finds it: the one its working tree's `.git`
/// opens, else its repository in `modules`, which has no working tree;
/// `null` when neither is there. With `options` null it is opened with the
/// superproject's own `user_config`.
pub fn openRepository(gpa: Allocator, io: Io, repo: *Repository, module: PathName, options: ?Repository.OpenOptions) Self.Error!?Repository {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    if (try gitlink.isRepository(gpa, io, wt, module.path)) return try openSubmodule(gpa, io, repo, module.path, options);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const where = moduleDir(arena_instance.allocator(), io, repo, module.name, module.path, null) catch |err| switch (err) {
        error.NoSubmoduleGitDir, error.GitDirInsideGitDir => return null,
        else => |e| return e,
    };
    var dir = disk_names.openDir(io, where.base.get(), where.path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    defer dir.close(io);
    if (!try discover.directory.isGitDirectory(io, dir)) return null;
    return try openModule(gpa, io, repo, dir, options);
}

/// A submodule's path and its name in `.gitmodules`.
pub const PathName = struct { path: []const u8, name: []const u8 };

/// The commit a repository's `HEAD` resolves to, or `null`.
fn headOf(gpa: Allocator, io: Io, repo: *Repository) Error!?Oid {
    const resolved = (repo.head(io) catch |err| switch (err) {
        error.MalformedRef, error.MalformedPackedRefs, error.SymbolicRefLoop, error.InvalidRefName => return null,
        else => |e| return e,
    }) orelse return null;
    gpa.free(resolved.name);
    return resolved.oid;
}

fn join(arena: Allocator, prefix: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return arena.dupe(u8, path);
    return arena.print("{s}{s}", .{ prefix, path });
}

//=========================================================================
// git submodule status
//=========================================================================

/// What `git submodule status` prints in its first column.
pub const State = enum(u8) {
    /// Not initialised, or initialised and not populated: `-`.
    not_initialized = '-',
    /// Its `HEAD` is the recorded commit: a space.
    current = ' ',
    /// Its `HEAD` is another commit: `+`.
    differs = '+',
    /// The superproject's index holds the gitlink unmerged: `U`.
    conflict = 'U',
};

/// One submodule, as `git submodule status` reports it.
pub const StatusEntry = struct {
    state: State,
    /// The recorded commit; the submodule's `HEAD` for `differs`, unless
    /// `StatusOptions.cached`; zeros for `conflict`.
    oid: Oid,
    /// Relative to the top superproject's working tree. Owned by the result.
    path: []const u8,
    /// Owned by the result.
    name: []const u8,
    /// 0 for the top superproject's own submodules.
    depth: u32,
};

/// What `status` found, in the order git prints it.
pub const Statuses = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    entries: []StatusEntry,

    /// Release the result.
    pub fn deinit(s: *Statuses) void {
        var arena = s.arena.promote(s.gpa);
        arena.deinit();
        s.* = undefined;
    }

    /// The entry at `path`, or `null`.
    pub fn find(s: *const Statuses, path: []const u8) ?StatusEntry {
        for (s.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }
};

/// How `status` behaves.
pub const StatusOptions = struct {
    /// Which submodules; see `list`.
    paths: ?[]const []const u8 = null,
    /// `--recursive`: the submodules of every populated submodule too.
    recursive: bool = false,
    /// `--cached`: the recorded commit even where `HEAD` differs.
    cached: bool = false,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// `git submodule status`: each submodule's state and commit.
///
/// A gitlink `.gitmodules` does not name is `error.NoSubmoduleMapping`, as
/// it is for git. The describe name git prints after the path is not
/// computed.
pub fn status(gpa: Allocator, io: Io, repo: *Repository, options: StatusOptions) Self.Error!Statuses {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    var out: std.ArrayList(StatusEntry) = .empty;
    try statusInto(arena_instance.allocator(), gpa, io, repo, options, options.paths, "", 0, &out);
    return .{ .gpa = gpa, .arena = arena_instance.state, .entries = out.items };
}

fn statusInto(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: StatusOptions,
    paths: ?[]const []const u8,
    prefix: []const u8,
    depth: u32,
    out: *std.ArrayList(StatusEntry),
) Error!void {
    if (depth > max_depth) return refuse(options.refusal, prefix, "", error.NestingTooDeep);
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, paths);
    defer listing.deinit();

    for (listing.entries) |entry| {
        const display = try join(arena, prefix, entry.path);
        const module = entry.module orelse return refuse(options.refusal, display, "", error.NoSubmoduleMapping);
        const name = try arena.dupe(u8, module.name);
        const recorded = entry.recorded orelse {
            try out.append(arena, .{ .state = .conflict, .oid = .zero(repo.objectFormat()), .path = display, .name = name, .depth = depth });
            continue;
        };
        var found: ?gitlink.GitDir = if (try isActive(arena, repo, module.name, entry.path))
            try gitlink.open(gpa, io, wt, entry.path)
        else
            null;
        if (found == null) {
            try out.append(arena, .{ .state = .not_initialized, .oid = recorded, .path = display, .name = name, .depth = depth });
            continue;
        }
        found.?.deinit(io);

        const checked_out = try gitlink.head(gpa, io, wt, entry.path);
        if (checked_out == null or checked_out.?.eql(recorded)) {
            try out.append(arena, .{ .state = .current, .oid = recorded, .path = display, .name = name, .depth = depth });
        } else {
            try out.append(arena, .{
                .state = .differs,
                .oid = if (options.cached) recorded else checked_out.?,
                .path = display,
                .name = name,
                .depth = depth,
            });
        }
        if (options.recursive) {
            var sub = try openSubmodule(gpa, io, repo, entry.path, options.open);
            defer sub.deinit(io);
            try statusInto(arena, gpa, io, &sub, options, null, try arena.print("{s}/", .{display}), depth + 1, out);
        }
    }
}

//=========================================================================
// The superproject's status: what `worktree.status` asks
//=========================================================================

/// Answers `worktree.engine.status`'s question about each populated submodule the
/// way `git status` does.
///
/// The ignore setting comes from `ProbeOptions.ignore` when given, which is
/// `--ignore-submodules`; else `submodule.<name>.ignore` from the
/// configuration, else from `.gitmodules`; else `ProbeOptions.unset`, else
/// `diff.ignoreSubmodules`.
/// `all` reports nothing, `dirty` only a moved `HEAD`, `untracked`
/// everything but untracked files. Content is a status run inside the
/// submodule with a probe of its own, so a change two submodules down shows
/// on the gitlink at the top — and a submodule of the submodule whose only
/// change is untracked files counts as untracked content, not as modified,
/// which is git's rule too.
pub const StatusProbe = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    repo: *Repository,
    modules: Gitmodules,
    options: ProbeOptions,
    depth: u32,
    /// What went wrong when `worktree.engine.status` returned
    /// `error.SubmoduleUnreadable`.
    failure: ?Failure = null,
    interface: worktree.SubmoduleProbe,

    /// How the probe reads settings.
    pub const ProbeOptions = struct {
        /// `--ignore-submodules=<when>`, which beats every setting. `all`
        /// leaves out a staged gitlink change as well, which no setting
        /// does.
        ignore: ?gitmodules.Ignore = null,
        /// Asks what taking a submodule away would lose, as git asks it with
        /// `--ignore-submodules=none` before it does: no setting is followed
        /// at any level, `ignore` included, and a submodule's directory that
        /// holds something but no repository has untracked content.
        for_removal: bool = false,
        /// Each submodule's filters, which a file its stat does not settle
        /// is compared through: by default the drivers its own configuration
        /// names.
        filters: FilterSource = .configured,
        /// The permission to run the filters' programs. `null` passes over
        /// those that are not required, and a required one is
        /// `error.SubmoduleUnreadable`.
        programs: ?program.Programs,
        /// What a submodule with no ignore setting of its own has, in place
        /// of `diff.ignoreSubmodules`, which git's plumbing does not read:
        /// `untracked` is `git diff-index`'s and `git describe`'s.
        unset: ?gitmodules.Ignore = null,
        /// What a submodule is whose `.git` is there and is no repository.
        unreadable: Unreadable = .unchanged,
        /// What each submodule's repository is opened with; `null` is the
        /// superproject's own `user_config`.
        open: ?Repository.OpenOptions = null,
    };

    /// What to make of a submodule whose `.git` is there and is no
    /// repository, a file naming a directory that is gone among them.
    pub const Unreadable = enum {
        /// Unchanged, as one nobody populated is.
        unchanged,
        /// `error.SubmoduleUnreadable`, as `git status` and `git describe`
        /// stop at it, unless its ignore setting leaves its content out.
        refused,
    };

    /// A submodule that could not be read, and why.
    pub const Failure = struct {
        path_buffer: [512]u8 = undefined,
        path_len: usize = 0,
        /// The error its repository gave.
        err: ErrorNamespace.Error,

        /// The submodule's path, from the superproject the probe serves.
        pub fn path(f: *const Failure) []const u8 {
            return f.path_buffer[0..f.path_len];
        }
    };

    /// A probe for `repo`, whose index — for the `.gitmodules` blob, when
    /// the working tree has no file — is `index`.
    pub fn init(gpa: Allocator, io: Io, repo: *Repository, index: *const Index, options: ProbeOptions) Self.Error!StatusProbe {
        return initAt(gpa, io, repo, index, options, 0);
    }

    fn initAt(gpa: Allocator, io: Io, repo: *Repository, index: *const Index, options: ProbeOptions, depth: u32) ErrorNamespace.Error!StatusProbe {
        return .{
            .gpa = gpa,
            .repo = repo,
            .modules = try loadGitmodules(gpa, io, repo, index),
            .options = options,
            .depth = depth,
            .interface = .{ .vtable = &.{ .inspect = inspect }, .ignore_staged = options.ignore == .all and !options.for_removal },
        };
    }

    /// Release the probe.
    pub fn deinit(p: *StatusProbe) void {
        p.modules.deinit();
        p.* = undefined;
    }

    /// The interface `worktree.engine.StatusOptions.submodules` takes. The probe
    /// must outlive the status call, and not move once this is handed out.
    pub fn probe(p: *StatusProbe) *worktree.SubmoduleProbe {
        return &p.interface;
    }

    fn inspect(interface: *worktree.SubmoduleProbe, io: Io, path: []const u8, recorded: Oid) worktree.Error!worktree.SubmoduleState {
        const p: *StatusProbe = @fieldParentPtr("interface", interface);
        return p.inspectPath(io, path, recorded) catch |err| return p.fail(path, err);
    }

    fn fail(p: *StatusProbe, path: []const u8, err: ErrorNamespace.Error) worktree.Error {
        if (err == error.SubmoduleUnreadable and p.failure != null) return error.SubmoduleUnreadable;
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) return error.Canceled;
        var failure: Failure = .{ .err = err };
        failure.path_len = @min(path.len, failure.path_buffer.len);
        @memcpy(failure.path_buffer[0..failure.path_len], path[0..failure.path_len]);
        p.failure = failure;
        return error.SubmoduleUnreadable;
    }

    fn inspectPath(p: *StatusProbe, io: Io, path: []const u8, recorded: Oid) ErrorNamespace.Error!worktree.SubmoduleState {
        var arena_instance: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();

        const ignore = try p.ignoreFor(arena, path);
        if (ignore == .all) return .{};
        const wt = p.repo.workDirectory() orelse return error.BareRepository;
        var found = (try gitlink.open(p.gpa, io, wt, path)) orelse {
            const refused = p.options.unreadable == .refused and ignore != .dirty and try gitlink.isBroken(p.gpa, io, wt, path);
            if (refused) return error.SubmoduleUnreadable;
            return .{ .untracked_content = p.options.for_removal and !try emptyOrAbsent(io, wt, path) };
        };
        found.deinit(io);
        if (p.depth >= max_depth) return error.NestingTooDeep;

        var sub = try openSubmodule(p.gpa, io, p.repo, path, p.options.open);
        defer sub.deinit(io);
        var nested_failure: ?Failure = null;
        const state = inspectRepository(p.gpa, io, &sub, recorded, ignore, p.options, p.depth + 1, &nested_failure) catch |err| {
            if (nested_failure) |nested| {
                // Say which submodule, from this superproject.
                var failure = nested;
                const full = arena.print("{s}/{s}", .{ path, nested.path() }) catch path;
                failure.path_len = @min(full.len, failure.path_buffer.len);
                @memcpy(failure.path_buffer[0..failure.path_len], full[0..failure.path_len]);
                p.failure = failure;
            }
            return err;
        };
        return state;
    }

    fn ignoreFor(p: *StatusProbe, arena: Allocator, path: []const u8) ErrorNamespace.Error!gitmodules.Ignore {
        if (p.options.for_removal) return .none;
        if (p.options.ignore) |forced| return forced;
        if (p.modules.byPath(path)) |module| {
            if (try configString(arena, p.repo.configuration(), try configKey(arena, module.name, "ignore"))) |text| {
                return gitmodules.Ignore.parse(text) orelse error.InvalidIgnore;
            }
            if (module.ignore) |from_file| return from_file;
        }
        if (p.options.unset) |unset| return unset;
        if (try configString(arena, p.repo.configuration(), "diff.ignoresubmodules")) |text| {
            return gitmodules.Ignore.parse(text) orelse error.InvalidIgnore;
        }
        return .none;
    }
};

/// What a submodule's working tree holds against `recorded`, under
/// `ignore`: git's `is_submodule_modified`, which reads a
/// `status --porcelain=2` run inside it. A submodule further down follows
/// its own settings, unless `options.for_removal`.
fn inspectRepository(
    gpa: Allocator,
    io: Io,
    sub: *Repository,
    recorded: Oid,
    ignore: gitmodules.Ignore,
    options: StatusProbe.ProbeOptions,
    depth: u32,
    failure: *?StatusProbe.Failure,
) Error!worktree.SubmoduleState {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var state: worktree.SubmoduleState = .{};
    if (try headOf(gpa, io, sub)) |checked_out| state.new_commits = !checked_out.eql(recorded);
    if (ignore == .dirty or ignore == .all) return state;

    var index = try sub.openIndex(io);
    defer index.deinit();
    var filters = try loadFilters(arena, gpa, io, sub, options.filters);
    defer if (filters) |*f| f.deinit(io);
    var loaded = try sub.loadWorktree(io, .{ .filters = if (filters) |*f| .{ .drivers = &f.drivers } else .none });
    defer loaded.deinit(io);

    var child_options = options;
    child_options.ignore = null;
    child_options.unset = null;
    var child = try StatusProbe.initAt(gpa, io, sub, &index, child_options, depth);
    defer child.deinit();
    var result = worktree.status(gpa, io, sub.workDirectory() orelse return error.BareRepository, .{ .index = &index, .db = sub.objectDatabase() }, .{
        .rules = loaded.rules(),
        .head_tree = try sub.headTree(io),
        .untracked = if (ignore == .untracked) .no else .normal,
        .submodules = child.probe(),
        .programs = options.programs,
    }) catch |err| {
        failure.* = child.failure;
        return err;
    };
    defer result.deinit();

    for (result.entries) |entry| {
        if (entry.unstaged == .ignored) continue;
        if (entry.unstaged == .untracked and entry.staged == .unmodified and !entry.conflicted) {
            state.untracked_content = true;
            continue;
        }
        if (entry.submodule) |nested| {
            if (nested.untracked_content) state.untracked_content = true;
            const untracked_only = nested.untracked_content and !nested.new_commits and !nested.modified_content;
            if (entry.conflicted or !untracked_only) state.modified_content = true;
            continue;
        }
        state.modified_content = true;
    }
    return state;
}

//=========================================================================
// git submodule init / sync / deinit
//=========================================================================

/// How `init` behaves.
pub const InitOptions = struct {
    /// Which submodules; see `list`. `null` is git's default: every one, or
    /// only the active ones when `submodule.active` is set.
    paths: ?[]const []const u8 = null,
    refusal: ?*Refusal = null,
};

/// What `init` wrote.
pub const InitOutcome = struct {
    /// Submodules whose url was copied into `.git/config`.
    registered: u32 = 0,
    /// Submodules given `submodule.<name>.active = true`.
    activated: u32 = 0,
};

/// `git submodule init`: copy each submodule's url and update strategy
/// from `.gitmodules` into `.git/config`, and mark it active.
///
/// A url already configured is left as it is. A relative one is resolved
/// against the default remote's url, or against the superproject's own
/// path when that remote has none, exactly as git resolves it.
pub fn init(gpa: Allocator, io: Io, repo: *Repository, options: InitOptions) Self.Error!InitOutcome {
    var outcome: InitOutcome = .{};
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, options.paths);
    defer listing.deinit();
    var edits: LocalEdits = .{ .arena = arena };

    const only_active = options.paths == null and repo.configuration().has("submodule.active");
    for (listing.entries) |entry| {
        if (only_active) {
            const m = entry.module orelse continue;
            if (!try isActive(arena, repo, m.name, entry.path)) continue;
        }
        const module = entry.module orelse return refuse(options.refusal, entry.path, "", error.NoSubmoduleMapping);

        if (!try isActive(arena, repo, module.name, entry.path)) {
            try edits.set(try configKey(arena, module.name, "active"), "true");
            outcome.activated += 1;
        }
        const url_key = try configKey(arena, module.name, "url");
        if (repo.configuration().get(url_key) == null) {
            const url = try moduleUrl(arena, io, repo, module, null, entry.path, options.refusal);
            try edits.set(url_key, url);
            outcome.registered += 1;
        }
        const update_key = try configKey(arena, module.name, "update");
        if (repo.configuration().get(update_key) == null) {
            if (module.update) |strategy| try edits.set(update_key, strategy.name());
        }
        if (repo.submodulePathConfig()) try setDefaultGitDir(arena, io, repo, module.name, &edits);
    }
    try edits.commit(io, repo);
    return outcome;
}

/// How `sync` behaves.
pub const SyncOptions = struct {
    /// Which submodules; see `list`.
    paths: ?[]const []const u8 = null,
    /// `--recursive`.
    recursive: bool = false,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// What `sync` wrote.
pub const SyncOutcome = struct {
    /// Submodules whose url in `.git/config` was rewritten.
    synced: u32 = 0,
    /// Populated submodules whose own remote was pointed at the url too.
    remotes: u32 = 0,
};

/// `git submodule sync`: rewrite each active submodule's url in
/// `.git/config` from `.gitmodules`, and point a populated submodule's
/// default remote at it.
///
/// A relative url is resolved twice, as git does: once for the
/// superproject's configuration, and once for the submodule's own remote,
/// where a superproject url that is itself relative needs a `../` for each
/// component of the submodule's path in front of it.
pub fn sync(gpa: Allocator, io: Io, repo: *Repository, options: SyncOptions) Self.Error!SyncOutcome {
    var outcome: SyncOutcome = .{};
    try syncIn(gpa, io, repo, options, options.paths, "", 0, &outcome);
    return outcome;
}

fn syncIn(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: SyncOptions,
    paths: ?[]const []const u8,
    prefix: []const u8,
    depth: u32,
    outcome: *SyncOutcome,
) Error!void {
    if (depth > max_depth) return refuse(options.refusal, prefix, "", error.NestingTooDeep);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, paths);
    defer listing.deinit();
    var edits: LocalEdits = .{ .arena = arena };

    for (listing.entries) |entry| {
        const module = entry.module orelse continue;
        const syncing: Syncing = .{ .path = entry.path, .module = module, .display = try join(arena, prefix, entry.path), .depth = depth };
        try syncOne(arena, gpa, io, repo, wt, syncing, options, &edits, outcome);
    }
    try edits.commit(io, repo);
}

/// A submodule `syncOne` syncs.
const Syncing = struct { path: []const u8, module: *const gitmodules.Submodule, display: []const u8, depth: u32 };

/// git's `sync_submodule`: one submodule, unless it is not active, its
/// setting in the superproject added to `edits`.
fn syncOne(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    wt: Io.Dir,
    syncing: Syncing,
    options: SyncOptions,
    edits: *LocalEdits,
    outcome: *SyncOutcome,
) Error!void {
    const module = syncing.module;
    const display = syncing.display;
    if (!try isActive(arena, repo, module.name, syncing.path)) return;
    try validatePath(io, wt, syncing.path, display, options.refusal, repo.settings().protect);

    var for_super: []const u8 = "";
    var for_sub: []const u8 = "";
    if (module.url != null) {
        for_super = try moduleUrl(arena, io, repo, module, null, display, options.refusal);
        for_sub = try moduleUrl(arena, io, repo, module, try upPath(arena, syncing.path), display, options.refusal);
    }
    try edits.set(try configKey(arena, module.name, "url"), for_super);
    outcome.synced += 1;

    var found = (try gitlink.open(gpa, io, wt, syncing.path)) orelse return;
    found.deinit(io);
    var sub = try openSubmodule(gpa, io, repo, syncing.path, options.open);
    defer sub.deinit(io);
    const remote = try moduleRemote(arena, io, repo, &sub, module);
    _ = try sub.writeConfig(io, .local, &.{.{ .set = .{ .name = try arena.print("remote.{s}.url", .{remote}), .value = for_sub } }}, .{});
    outcome.remotes += 1;
    if (options.recursive) {
        try syncIn(gpa, io, &sub, options, null, try arena.print("{s}/", .{display}), syncing.depth + 1, outcome);
    }
}

//=========================================================================
// git submodule set-url and set-branch
//=========================================================================

/// How `setUrl` behaves.
pub const SetUrlOptions = struct {
    /// What the submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// `git submodule set-url`: `submodule.<name>.url` in the working tree's
/// `.gitmodules` set to `module.url` for the submodule at `module.path`,
/// and that submodule synced, as `sync` syncs one. The file is not staged.
///
/// With no `.gitmodules` in the working tree this is
/// `error.NoSubmoduleMapping`, where git, reading the index's, writes a new
/// file that holds this one setting and none of the others. A url
/// `gitmodules.checkUrl` refuses is `error.DisallowedUrl`, where git writes
/// it and then does not read it back.
pub fn setUrl(gpa: Allocator, io: Io, repo: *Repository, module: PathUrl, options: SetUrlOptions) Self.Error!SyncOutcome {
    if (!try gitmodules.checkUrl(gpa, module.url)) return refuse(options.refusal, module.path, module.url, error.DisallowedUrl);
    _ = try editModule(gpa, io, repo, .{ .path = module.path, .variable = .url, .value = module.url }, options.refusal);

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var index = try repo.openIndex(io);
    defer index.deinit();
    var modules = try loadGitmodules(gpa, io, repo, &index);
    defer modules.deinit();
    const found = modules.byPath(module.path) orelse return refuse(options.refusal, module.path, ".gitmodules", error.NoSubmoduleMapping);
    var edits: LocalEdits = .{ .arena = arena };
    var outcome: SyncOutcome = .{};
    const syncing: Syncing = .{ .path = module.path, .module = found, .display = module.path, .depth = 0 };
    try syncOne(arena, gpa, io, repo, wt, syncing, .{ .open = options.open, .refusal = options.refusal }, &edits, &outcome);
    try edits.commit(io, repo);
    return outcome;
}

/// A submodule's path and the branch `update --remote` is to bring it to.
pub const PathBranch = struct {
    path: []const u8,
    /// `null` is `--default`: no branch named.
    branch: ?[]const u8,
};

/// `git submodule set-branch`: `submodule.<name>.branch` in the working
/// tree's `.gitmodules` set for the submodule at `module.path`, or taken
/// out. Whether the file changed: git exits 1 where there was no branch to
/// take out. The file is not staged; with none in the working tree this is
/// `error.NoSubmoduleMapping`, as `setUrl` has it.
pub fn setBranch(gpa: Allocator, io: Io, repo: *Repository, module: PathBranch, refusal: ?*Refusal) Self.Error!bool {
    const had = try editModule(gpa, io, repo, .{ .path = module.path, .variable = .branch, .value = module.branch }, refusal);
    return had or module.branch != null;
}

/// A setting of the submodule at `path`, `null` to take it out.
const ModuleEdit = struct { path: []const u8, variable: enum { url, branch }, value: ?[]const u8 };

/// `edit` made in the working tree's `.gitmodules`. Whether the setting was
/// there before.
fn editModule(gpa: Allocator, io: Io, repo: *Repository, edit: ModuleEdit, refusal: ?*Refusal) Error!bool {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var index = try repo.openIndex(io);
    defer index.deinit();
    var modules = (try gitmodulesToEdit(gpa, io, repo, &index)) orelse return refuse(refusal, edit.path, ".gitmodules", error.NoSubmoduleMapping);
    defer modules.deinit();
    const module = modules.byPath(edit.path) orelse return refuse(refusal, edit.path, ".gitmodules", error.NoSubmoduleMapping);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const key = try configKey(arena_instance.allocator(), module.name, @tagName(edit.variable));
    _ = try repo.writeConfigFile(io, wt, ".gitmodules", &.{if (edit.value) |value|
        .{ .set = .{ .name = key, .value = value } }
    else
        .{ .unset = .{ .name = key } }});
    return switch (edit.variable) {
        .url => module.url != null,
        .branch => module.branch != null,
    };
}

/// How `deinitialize` behaves.
pub const DeinitOptions = struct {
    /// Which submodules; see `list`. `null` is every one, which is what
    /// git's `--all` asks for.
    paths: ?[]const []const u8 = null,
    /// `--force`: remove a working tree with local changes.
    force: bool = false,
    /// What each submodule's repository is opened with, to look for local
    /// changes; `null` is the superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    /// The filters local changes are looked for through, and the permission
    /// to run their programs, as `StatusProbe.ProbeOptions` takes them.
    filters: FilterSource = .configured,
    programs: ?program.Programs,
    refusal: ?*Refusal = null,
};

/// What `deinitialize` did.
pub const DeinitOutcome = struct {
    /// Working trees removed and left as an empty directory.
    cleared: u32 = 0,
    /// Submodules whose `[submodule "<name>"]` left `.git/config`.
    unregistered: u32 = 0,
    /// `.git` directories moved into `modules/` first, so the repository
    /// outlives its working tree.
    absorbed: u32 = 0,
};

/// `git submodule deinit`: remove each submodule's working tree, leave an
/// empty directory where it was, and remove its section from
/// `.git/config`. Its repository stays in `modules/<name>`, so an `update`
/// brings it back without a fetch.
///
/// Without `force` a submodule with anything to lose is refused, which is
/// what git decides by asking `git rm -n`: a `HEAD` moved from the recorded
/// commit, modified content, untracked files, a gitlink change staged in
/// the superproject, or files in a directory with no repository. Every
/// submodule is asked before anything is moved or removed, so a refusal
/// leaves them all as they were. A `.git` directory inside a working tree
/// that goes is moved into `modules/` first, as `absorbGitDirs` moves it,
/// with those of the submodules inside. One no repository opens in, its
/// `HEAD` damaged say, is `error.NotARepository`, `force` or not: it may be
/// all there is of the history, and git stops there too.
pub fn deinit(gpa: Allocator, io: Io, repo: *Repository, options: DeinitOptions) Self.Error!DeinitOutcome {
    var outcome: DeinitOutcome = .{};
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, options.paths);
    defer listing.deinit();
    const head_tree = try repo.headTree(io);

    for (listing.entries) |entry| {
        if (entry.module == null) continue;
        try validatePath(io, wt, entry.path, entry.path, options.refusal, repo.settings().protect);
        _ = try inPlace(gpa, io, wt, .{ .path = entry.path, .display = entry.path }, options.refusal);
        if (options.force) continue;
        const on_disk = try fs.statAt(io, wt, entry.path);
        if (on_disk == null or on_disk.?.kind != .directory) continue;
        if (try hasLocalChanges(gpa, io, repo, entry, head_tree, .{
            .open = options.open,
            .for_removal = true,
            .filters = options.filters,
            .programs = options.programs,
        })) {
            return refuse(options.refusal, entry.path, "", error.LocalModifications);
        }
    }

    for (listing.entries) |entry| {
        const module = entry.module orelse continue;
        const on_disk = try fs.statAt(io, wt, entry.path);
        if (on_disk != null and on_disk.?.kind == .directory) {
            const in_place = try inPlace(gpa, io, wt, .{ .path = entry.path, .display = entry.path }, options.refusal);
            // `git rm -n` moves the ones nested in an absorbed submodule too.
            if (in_place or (!options.force and try gitlink.isRepository(gpa, io, wt, entry.path))) {
                const absorbed = try absorbGitDirs(gpa, io, repo, .{ .paths = &.{entry.path}, .open = options.open, .refusal = options.refusal });
                outcome.absorbed += absorbed.moved;
            }
            const where = try moduleDir(arena, io, repo, module.name, entry.path, options.refusal);
            try disk_names.deleteTree(io, wt, entry.path);
            outcome.cleared += 1;
            var module_dir = disk_names.openDir(io, where.base.get(), where.path, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => null,
            };
            if (module_dir) |*dir| {
                defer dir.close(io);
                if (try discover.directory.isGitDirectory(io, dir.*)) try setCoreWorktree(io, repo, dir.*, null);
            }
        }
        wt.createDirPath(io, entry.path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        const written = try repo.writeConfig(io, .local, &.{.{ .remove_section = .{ .section = "submodule", .subsection = module.name } }}, .{});
        if (written.sections_removed != 0) outcome.unregistered += 1;
    }
    return outcome;
}

/// git's `submodule--helper migrate-gitdir-configs`: each repository in
/// `modules/` that no `submodule.<name>.gitdir` names is given one, as
/// `init` gives one, then the format moves to version 1 and
/// `extensions.submodulePathConfig` is turned on. How many were given one.
pub fn migrateGitDirConfigs(gpa: Allocator, io: Io, repo: *Repository) Self.Error!usize {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var edits: LocalEdits = .{ .arena = arena };
    var migrated: usize = 0;
    if (repo.gitDirectory().openDir(io, "modules", .{ .iterate = true })) |modules_const| {
        var modules = modules_const;
        defer modules.close(io);
        var it = modules.iterate();
        while (try it.next(io)) |entry| {
            var dir = modules.openDir(io, entry.name, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            defer dir.close(io);
            if (!try discover.directory.isGitDirectory(io, dir)) continue;
            if (repo.configuration().get(try configKey(arena, entry.name, "gitdir")) != null) continue;
            try setDefaultGitDir(arena, io, repo, try arena.dupe(u8, entry.name), &edits);
            migrated += 1;
        }
    } else |err| if (err == error.Canceled) return error.Canceled;
    const version = try repo.configuration().getInt(c_int, "core.repositoryformatversion", 0);
    if (version == 0) try edits.set("core.repositoryformatversion", "1");
    try edits.set("extensions.submodulePathConfig", "true");
    try edits.commit(io, repo);
    return migrated;
}

/// Where a submodule's repository lives, as git's `submodule_name_to_gitdir`
/// has it: `modules/<name>` in the superproject's git directory, or under
/// `extensions.submodulePathConfig` the path `submodule.<name>.gitdir`
/// names -- from the top of the working tree, as git writes it, unless
/// absolute. Checked as git checks it each time.
const ModuleDir = struct {
    /// The repository's, or the process's working directory: never closed here.
    base: aegis.own.Unowned(Io.Dir),
    path: []const u8,

    fn absolute(m: ModuleDir, arena: Allocator, io: Io) Error![]const u8 {
        if (std.Io.Dir.path.isAbsolute(m.path)) return m.path;
        const base = try fs.realPathAlloc(arena, io, m.base.get(), ".");
        return arena.print("{s}/{s}", .{ base, m.path });
    }
};

fn moduleDir(arena: Allocator, io: Io, repo: *Repository, name: []const u8, display: []const u8, refusal: ?*Refusal) Error!ModuleDir {
    if (!repo.submodulePathConfig()) {
        try validateGitDir(arena, io, repo.gitDirectory(), name, display, refusal);
        return .{ .base = .of(repo.gitDirectory()), .path = try arena.print("modules/{s}", .{name}) };
    }
    const value = repo.configuration().get(try configKey(arena, name, "gitdir")) orelse
        return refuse(refusal, display, try configKey(arena, name, "gitdir"), error.NoSubmoduleGitDir);
    const found = configuredDir(repo, value);
    if (!try encodedGitDirOk(arena, io, repo, found, name)) return refuse(refusal, display, value, error.GitDirInsideGitDir);
    return found;
}

/// Where a `submodule.<name>.gitdir` of `value` is.
fn configuredDir(repo: *const Repository, value: []const u8) ModuleDir {
    return if (std.Io.Dir.path.isAbsolute(value)) .{ .base = .of(Io.Dir.cwd()), .path = value } else .{ .base = .of(repo.topDirectory()), .path = value };
}

/// Whether a `submodule.<name>.gitdir`, of any name, is the directory `dir`.
fn isConfiguredDir(io: Io, repo: *const Repository, dir: Io.Dir) Io.Cancelable!bool {
    if (!repo.submodulePathConfig()) return false;
    for (repo.configuration().entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.section, "submodule") or !std.ascii.eqlIgnoreCase(entry.name, "gitdir")) continue;
        const named = configuredDir(repo, entry.value orelse continue);
        if (try fs.sameFile(io, dir, ".", named.base.get(), named.path)) return true;
    }
    return false;
}

/// git's `validate_submodule_encoded_git_dir`: the last name after a
/// `/modules/` holds no slash, no other submodule's `gitdir` is the same
/// repository, and under `core.ignoreCase` no name beside it differs only in
/// case.
fn encodedGitDirOk(arena: Allocator, io: Io, repo: *Repository, dir: ModuleDir, name: []const u8) Error!bool {
    const marker = "/modules/";
    const at = std.mem.findLast(u8, dir.path, marker) orelse return false;
    const last = dir.path[at + marker.len ..];
    if (std.mem.findScalar(u8, last, '/') != null) return false;
    const is_git_dir = if (disk_names.openDir(io, dir.base.get(), dir.path, .{})) |d_const| blk: {
        var d = d_const;
        defer d.close(io);
        break :blk try discover.directory.isGitDirectory(io, d);
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => false,
    };
    if (is_git_dir) {
        // `submodule_conflicts_with_existing`.
        const mine = try dir.absolute(arena, io);
        for (repo.configuration().entries.items) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.section, "submodule") or !std.ascii.eqlIgnoreCase(entry.name, "gitdir")) continue;
            if (std.mem.eql(u8, entry.subsection, name)) continue;
            const value = entry.value orelse continue;
            const theirs = configuredDir(repo, value);
            if (std.mem.eql(u8, mine, try theirs.absolute(arena, io))) return false;
        }
    }
    if (repo.settings().ignore_case) {
        // `check_casefolding_conflict`.
        const parent = std.Io.Dir.path.dirnamePosix(dir.path) orelse return true;
        var modules = disk_names.openDir(io, dir.base.get(), parent, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return true,
        };
        defer modules.close(io);
        const suffixes_match = std.mem.eql(u8, last, name);
        var it = modules.iterate();
        while (try it.next(io)) |entry| {
            if ((suffixes_match or is_git_dir) and std.ascii.eqlIgnoreCase(entry.name, name) and !std.mem.eql(u8, entry.name, name)) return false;
        }
    }
    return true;
}

/// git's `create_default_gitdir_config`, under
/// `extensions.submodulePathConfig`: `submodule.<name>.gitdir` set, unless it
/// is, to the first of `modules/<name>`, the name percent-encoded as RFC
/// 3986 allows, then with its capitals encoded too, then either with a
/// digit after, then the name's blob hash, that passes git's check.
fn setDefaultGitDir(arena: Allocator, io: Io, repo: *Repository, name: []const u8, edits: *LocalEdits) Error!void {
    const key = try configKey(arena, name, "gitdir");
    if (repo.configuration().get(key) != null) return;
    const git_dir = try gitDirText(arena, io, repo);
    var candidates: std.ArrayList([]const u8) = .empty;
    try candidates.append(arena, name);
    const encoded = try percentEncoded(arena, name, false);
    const folded = try percentEncoded(arena, name, true);
    try candidates.appendSlice(arena, &.{ encoded, folded });
    for ('0'..'9' + 1) |digit| {
        const c: u8 = @intCast(digit);
        try candidates.appendSlice(arena, &.{ try arena.print("{s}{c}", .{ encoded, c }), try arena.print("{s}{c}", .{ folded, c }) });
    }
    var hasher: hash.Hasher = .init(repo.objectFormat());
    hasher.update(try arena.print("blob {d}\x00", .{name.len}));
    hasher.update(name);
    var hex: [hash.max_hex_len]u8 = undefined;
    try candidates.append(arena, try arena.dupe(u8, hasher.final().hex(&hex)));
    for (candidates.items) |candidate| {
        const path = try arena.print("{s}/modules/{s}", .{ git_dir, candidate });
        const dir = configuredDir(repo, path);
        // git checks each as `validate_submodule_git_dir` does: before the
        // extension is on, as a migration runs, the plain name alone.
        if (repo.submodulePathConfig()) {
            if (!try encodedGitDirOk(arena, io, repo, dir, name)) continue;
        } else {
            validateGitDir(arena, io, repo.gitDirectory(), name, name, null) catch |err| switch (err) {
                error.GitDirInsideGitDir => return error.NoSubmoduleGitDir,
                else => |e| return e,
            };
        }
        return edits.set(key, path);
    }
    return error.NoSubmoduleGitDir;
}

/// The superproject's git directory as git names it from the top of its
/// working tree: `.git` where it is there, its absolute path otherwise.
fn gitDirText(arena: Allocator, io: Io, repo: *Repository) Error![]const u8 {
    const git_dir = try fs.realPathAlloc(arena, io, repo.gitDirectory(), ".");
    const top = try fs.realPathAlloc(arena, io, repo.topDirectory(), ".");
    const local = try arena.print("{s}/.git", .{top});
    return if (std.mem.eql(u8, git_dir, local)) ".git" else git_dir;
}

/// `strbuf_addstr_urlencode` with git's `is_rfc3986_unreserved`, or with
/// `fold` its `is_casefolding_rfc3986_unreserved`, which encodes capitals.
fn percentEncoded(arena: Allocator, name: []const u8, fold: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        const kept = (std.ascii.isLower(c) or std.ascii.isDigit(c) or (!fold and std.ascii.isUpper(c))) or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (kept) try out.append(arena, c) else try out.print(arena, "%{x:0>2}", .{c});
    }
    return out.items;
}

/// What `git rm -n` refuses a submodule for: a staged gitlink change, a
/// `HEAD` other than the recorded commit, modified content, or untracked
/// files, in it or in a submodule of its own, whatever `ignore` says; and
/// for holding anything when no repository is there.
fn hasLocalChanges(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    entry: Entry,
    head_tree: ?Oid,
    options: StatusProbe.ProbeOptions,
) Error!bool {
    const recorded = entry.recorded orelse return true;
    const in_head = if (head_tree) |tree| try repo.objectDatabase().treeEntry(io, tree, entry.path) else null;
    if (in_head == null or !in_head.?.oid.eql(recorded)) return true;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var found = (try gitlink.open(gpa, io, wt, entry.path)) orelse return !try emptyOrAbsent(io, wt, entry.path);
    found.deinit(io);
    var sub = try openSubmodule(gpa, io, repo, entry.path, options.open);
    defer sub.deinit(io);
    var failure: ?StatusProbe.Failure = null;
    const state = try inspectRepository(gpa, io, &sub, recorded, .none, options, 1, &failure);
    return !state.isClean();
}

//=========================================================================
// git submodule absorbgitdirs
//=========================================================================

/// How `absorbGitDirs` behaves.
pub const AbsorbOptions = struct {
    /// Which submodules; see `list`.
    paths: ?[]const []const u8 = null,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// What `absorbGitDirs` did.
pub const AbsorbOutcome = struct {
    /// `.git` directories moved into `modules/<name>`.
    moved: u32 = 0,
    /// `.git` files pointed back at `modules/<name>` after the directory
    /// they named moved away with the submodule above them.
    reconnected: u32 = 0,
};

/// `git submodule absorbgitdirs`: move each submodule's `.git` directory
/// into `modules/<name>` in the superproject's git directory, and leave
/// a `.git` file behind that names it. Every populated submodule is then
/// absorbed into in turn, so nested ones land in
/// `modules/<outer>/modules/<inner>`; a nested `.git` file left pointing at
/// where its parent's directory used to be is pointed at where it went.
pub fn absorbGitDirs(gpa: Allocator, io: Io, repo: *Repository, options: AbsorbOptions) Self.Error!AbsorbOutcome {
    var outcome: AbsorbOutcome = .{};
    try absorbIn(gpa, io, repo, options, options.paths, "", 0, &outcome);
    return outcome;
}

fn absorbIn(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: AbsorbOptions,
    paths: ?[]const []const u8,
    prefix: []const u8,
    depth: u32,
    outcome: *AbsorbOutcome,
) Error!void {
    if (depth > max_depth) return refuse(options.refusal, prefix, "", error.NestingTooDeep);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, paths);
    defer listing.deinit();

    for (listing.entries) |entry| {
        const display = try join(arena, prefix, entry.path);
        try validatePath(io, wt, entry.path, display, options.refusal, repo.settings().protect);
        const dot_git = try arena.print("{s}/.git", .{entry.path});
        const git_entry = (try fs.statAt(io, wt, dot_git)) orelse continue;

        if (git_entry.kind == .directory) {
            _ = try inPlace(gpa, io, wt, .{ .path = entry.path, .display = display }, options.refusal);
            const module = entry.module orelse return refuse(options.refusal, display, "", error.NoSubmoduleMapping);
            try relocate(arena, io, repo, module, entry.path, display, options.refusal);
            outcome.moved += 1;
        } else if (try gitlink.open(gpa, io, wt, entry.path)) |found_const| {
            var found = found_const;
            found.deinit(io);
        } else {
            // A `.git` file naming nothing: the directory it named moved
            // with the submodule this one lives in.
            const module = entry.module orelse return refuse(options.refusal, display, "", error.NoSubmoduleMapping);
            const where = try moduleDir(arena, io, repo, module.name, display, options.refusal);
            var module_dir = disk_names.openDir(io, where.base.get(), where.path, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            defer module_dir.close(io);
            if (!try discover.directory.isGitDirectory(io, module_dir)) continue;
            var work = try disk_names.openDir(io, wt, entry.path, .{});
            defer work.close(io);
            try connect(arena, io, repo, work, try fs.realPathAlloc(arena, io, work, "."), module_dir, try fs.realPathAlloc(arena, io, module_dir, "."));
            outcome.reconnected += 1;
        }

        var sub = try openSubmodule(gpa, io, repo, entry.path, options.open);
        defer sub.deinit(io);
        try absorbIn(gpa, io, &sub, options, null, try arena.print("{s}/", .{display}), depth + 1, outcome);
    }
}

/// A submodule's path in its superproject, and as a refusal names it.
const Place = struct { path: []const u8, display: []const u8 };

/// Whether the submodule's `.git` is a directory: its repository, in place.
/// One no repository opens in is refused rather than moved or removed, as
/// git dies there with the directory as it was.
fn inPlace(gpa: Allocator, io: Io, wt: Io.Dir, at: Place, refusal: ?*Refusal) Error!bool {
    const dot_git = try std.mem.concat(gpa, u8, &.{ at.path, "/.git" });
    defer gpa.free(dot_git);
    const found = try fs.statAt(io, wt, dot_git) orelse return false;
    if (found.kind != .directory) return false;
    if (!try gitlink.isRepository(gpa, io, wt, at.path)) return refuse(refusal, at.display, "", error.NotARepository);
    return true;
}

/// Move `<path>/.git` to `modules/<name>` and connect the two.
fn relocate(
    arena: Allocator,
    io: Io,
    repo: *Repository,
    module: *const gitmodules.Submodule,
    path: []const u8,
    display: []const u8,
    refusal: ?*Refusal,
) Error!void {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const dot_git = try arena.print("{s}/.git", .{path});
    if (disk_names.openDir(io, wt, try arena.print("{s}/worktrees", .{dot_git}), .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var it = dir.iterate();
        if (try it.next(io) != null) return refuse(refusal, display, "", error.SubmoduleHasWorktrees);
    } else |err| if (err == error.Canceled) return error.Canceled;
    const where = try moduleDir(arena, io, repo, module.name, display, refusal);
    const target = where.path;
    if (try fs.statAt(io, where.base.get(), target) != null) return refuse(refusal, display, target, error.GitDirExists);
    if (std.Io.Dir.path.dirnamePosix(target)) |parent| try fs.makeDirs(io, where.base.get(), parent, repo.sharedPermissions());
    try wt.rename(dot_git, where.base.get(), target, io);

    var work = try disk_names.openDir(io, wt, path, .{});
    defer work.close(io);
    var module_dir = try disk_names.openDir(io, where.base.get(), target, .{});
    defer module_dir.close(io);
    try connect(arena, io, repo, work, try fs.realPathAlloc(arena, io, work, "."), module_dir, try fs.realPathAlloc(arena, io, module_dir, "."));
}

//=========================================================================
// What git rm and git mv do to a submodule
//=========================================================================

/// What `gitmodulesStaged` reads the file through.
pub const GitmodulesStagedOptions = struct {
    /// The filters. With none a required one is refused and any other passed
    /// over. No hook runs here.
    grants: Grants,
};

/// Whether `.gitmodules` in the working tree, read through its filters,
/// holds what the index does, so an edit to it can be staged without taking
/// other changes along: git's `is_staging_gitmodules_ok`. No file, or no
/// entry for one, is fine.
pub fn gitmodulesStaged(gpa: Allocator, io: Io, repo: *Repository, index: *const Index, options: GitmodulesStagedOptions) Self.Error!bool {
    const wt = repo.workDirectory() orelse return true;
    const entry = index.find(".gitmodules") orelse return true;
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    return !try worktree.differsFromIndex(gpa, io, wt, .{ .index = index, .entry = entry.*, .db = repo.objectDatabase(), .programs = options.grants.programs }, state.rules());
}

/// Take the `submodule.<name>` section whose path is `path` out of
/// `.gitmodules`: git's `remove_path_from_gitmodules`. Whether it went; with
/// no file, or no section for the path, nothing changes.
pub fn removeFromGitmodules(gpa: Allocator, io: Io, repo: *Repository, index: *const Index, path: []const u8) Self.Error!bool {
    var modules = (try gitmodulesToEdit(gpa, io, repo, index)) orelse return false;
    defer modules.deinit();
    const module = modules.byPath(path) orelse return false;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const written = try repo.writeConfigFile(io, wt, ".gitmodules", &.{.{ .remove_section = .{ .section = "submodule", .subsection = module.name } }});
    return written.sections_removed != 0;
}

/// A submodule's path before and after a move.
pub const PathMove = struct { old: []const u8, new: []const u8 };

/// Point the `.gitmodules` section whose path is `move.old` at `move.new`:
/// git's `update_path_in_gitmodules`. Whether it did; with no file, or no
/// section for the path, nothing changes.
pub fn moveInGitmodules(gpa: Allocator, io: Io, repo: *Repository, index: *const Index, move: PathMove) Self.Error!bool {
    var modules = (try gitmodulesToEdit(gpa, io, repo, index)) orelse return false;
    defer modules.deinit();
    const module = modules.byPath(move.old) orelse return false;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const key = try std.mem.concat(gpa, u8, &.{ "submodule.", module.name, ".path" });
    defer gpa.free(key);
    _ = try repo.writeConfigFile(io, wt, ".gitmodules", &.{.{ .set = .{ .name = key, .value = move.new } }});
    return true;
}

/// `.gitmodules` as an edit to it reads it, or `null` when the working tree
/// has none.
fn gitmodulesToEdit(gpa: Allocator, io: Io, repo: *Repository, index: *const Index) Error!?Gitmodules {
    const wt = repo.workDirectory() orelse return null;
    if (try fs.statAt(io, wt, ".gitmodules") == null) return null;
    if (isUnmerged(index, ".gitmodules")) return error.GitmodulesUnmerged;
    return try loadGitmodules(gpa, io, repo, index);
}

/// The git directory the `.git` file in the submodule at `path` names, as
/// an absolute path in `arena`; `null` when `<path>/.git` is not a `.git`
/// file, a directory among them. git's `read_gitfile`, which `mv` asks
/// before the working tree moves and the file's relative path with it.
pub fn gitDirOf(arena: Allocator, io: Io, repo: *Repository, path: []const u8) Self.Error!?[]const u8 {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var work = try disk_names.openDir(io, wt, path, .{});
    defer work.close(io);
    const named = (try gitfile.read(arena, io, work, ".git")) orelse return null;
    var git_dir = try gitfile.open(io, work, named, .{});
    defer git_dir.deinit(io);
    return try fs.realPathAlloc(arena, io, git_dir.borrow().*, ".");
}

/// Connect the working tree at `path` and the git directory `git_dir`, an
/// absolute path, to each other, then each active submodule inside it to
/// its own: git's `connect_work_tree_and_git_dir` after a move.
pub fn connectGitDir(gpa: Allocator, io: Io, repo: *Repository, path: []const u8, git_dir: []const u8) Self.Error!void {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    try connectAt(gpa, io, repo, wt, path, git_dir, 0);
}

fn connectAt(gpa: Allocator, io: Io, repo: *Repository, wt: Io.Dir, path: []const u8, git_dir: []const u8, depth: u32) Error!void {
    if (depth > max_depth) return error.NestingTooDeep;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    // Both made if they are not there, as git's are.
    try fs.makeDirs(io, wt, path, repo.sharedPermissions());
    try fs.makeDirs(io, Io.Dir.cwd(), git_dir, repo.sharedPermissions());
    var work = try disk_names.openDir(io, wt, path, .{});
    defer work.close(io);
    var module_dir = try disk_names.openDir(io, .cwd(), git_dir, .{});
    defer module_dir.close(io);
    try connect(arena, io, repo, work, try fs.realPathAlloc(arena, io, work, "."), module_dir, try fs.realPathAlloc(arena, io, module_dir, "."));

    // `connect_wt_gitdir_in_nested`: a working tree no repository opens at
    // has nothing nested to connect.
    var sub = openSubmodule(gpa, io, repo, path, .{}) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return,
    };
    defer sub.deinit(io);
    const sub_wt = sub.workDirectory() orelse return;
    var index = try sub.openIndex(io);
    defer index.deinit();
    var modules = try loadGitmodules(gpa, io, &sub, &index);
    defer modules.deinit();
    for (index.items(), 0..) |entry, i| {
        if (entry.mode != .gitlink) continue;
        if (i > 0 and std.mem.eql(u8, index.items()[i - 1].path, entry.path)) continue;
        const module = modules.byPath(entry.path) orelse continue;
        if (!try isActive(arena, &sub, module.name, entry.path)) continue;
        const nested = try (try moduleDir(arena, io, &sub, module.name, entry.path, null)).absolute(arena, io);
        try connectAt(gpa, io, &sub, sub_wt, entry.path, nested, depth + 1);
    }
}

//=========================================================================
// git submodule update
//=========================================================================

/// What `update` asks for when a submodule's repository or commit is not on
/// the disk. The wire protocol is not this module's; a caller that has one
/// hands it in here.
///
/// A node its owner embeds, found again from the node by `@fieldParentPtr`.
pub const Transport = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// Fill `request.git_dir`, an empty directory, with the repository
        /// at `request.url`, the way `git clone --no-checkout
        /// --separate-git-dir` leaves one: a non-bare repository with its
        /// objects, its refs, `HEAD` on the default branch, and
        /// `remote.origin` configured. `update` writes the `.git` file and
        /// `core.worktree` itself, and checks out the commit.
        clone: *const fn (transport: *Transport, gpa: Allocator, io: Io, request: CloneRequest) TransportError!void,
        /// Fetch into `request.repo`, a submodule's repository, from
        /// `request.remote` what its configured refspecs name, as git's
        /// `fetch` inside the submodule does; and then `request.want`, when
        /// one is given and still missing, asked for by name.
        fetch: *const fn (transport: *Transport, gpa: Allocator, io: Io, request: FetchRequest) TransportError!void,
        /// Bring `oids`, which `repo` -- a submodule's repository that is a
        /// partial clone -- was promised, from its promisor remotes: what
        /// git's lazy fetch does when a checkout reads one. `update` has
        /// every read of a missing object in such a submodule ask; `null`
        /// leaves it missing.
        fetchPromised: ?*const fn (transport: *Transport, gpa: Allocator, io: Io, repo: *Repository, oids: []const Oid) TransportError!void = null,
    };

    pub fn clone(t: *Transport, gpa: Allocator, io: Io, request: CloneRequest) TransportError!void {
        return t.vtable.clone(t, gpa, io, request);
    }

    pub fn fetch(t: *Transport, gpa: Allocator, io: Io, request: FetchRequest) TransportError!void {
        return t.vtable.fetch(t, gpa, io, request);
    }
};

/// A submodule's reads of what it was promised, sent to the transport
/// while `update` has its repository open.
const Promised = struct {
    gpa: Allocator,
    repo: *Repository,
    transport: *Transport,
    interface: odb.Odb.Lazy = .{ .vtable = &.{ .fetch = fetch } },

    /// Install on `repo` when it is a partial clone and `transport` fetches
    /// what is promised.
    fn install(p: *Promised, arena: Allocator) Allocator.Error!void {
        if (p.transport.vtable.fetchPromised == null) return;
        if ((try promisors.remotes(arena, p.repo.configuration())).len == 0) return;
        p.repo.objectDatabase().lazy = &p.interface;
    }

    fn uninstall(p: *Promised) void {
        if (p.repo.objectDatabase().lazy) |lazy| if (lazy == &p.interface) {
            p.repo.objectDatabase().lazy = null;
        };
    }

    fn fetch(lazy: *odb.Odb.Lazy, io: Io, oids: []const Oid) odb.Odb.Lazy.FetchError!void {
        const p: *Promised = @fieldParentPtr("interface", lazy);
        p.transport.vtable.fetchPromised.?(p.transport, p.gpa, io, p.repo, oids) catch |err| return switch (err) {
            error.TransportFailed => error.PromisorFetchFailed,
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
        };
    }
};

/// What `Transport.VTable.clone` is asked to clone.
pub const CloneRequest = struct {
    url: []const u8,
    /// The empty directory to fill, which `update` opened and closes.
    git_dir: aegis.own.Unowned(Io.Dir),
    /// The submodule's name and the repository it is a submodule of, whose
    /// `submodule.alternateLocation` and lenders the clone may borrow from;
    /// `null` for a clone that borrows nothing.
    within: ?Within = null,
    /// Whether other clones run beside this one, on other tasks, as
    /// `UpdateOptions.jobs` has them: what the transport shares between
    /// clones it then keeps safe, and a clone runs without progress or a
    /// prompt, which answer on the caller's task.
    beside: bool = false,
    /// `UpdateOptions.hooks`, for the hooks of the repository the clone
    /// makes.
    hooks: ?hooks_mod.Options,

    pub const Within = struct { name: []const u8, superproject: *Repository };
};

/// What `Transport.VTable.fetch` is asked to fetch.
pub const FetchRequest = struct {
    repo: *Repository,
    remote: []const u8,
    want: ?Oid = null,
    /// `repo`'s hooks, or `null` for none.
    hooks: ?*hooks_mod.Runner,
};

/// Errors a `Transport` may give. Its own detail is its to keep.
pub const TransportError = error{TransportFailed} || Allocator.Error || Io.Cancelable;

/// How `update` merges inside a submodule: `commit.merging.Options`, which
/// says what each field does, but for `grants`.
pub const MergeOptions = struct {
    who: object.Signature,
    /// What may run. `null` is the update's own: `UpdateOptions.programs`,
    /// and the submodule's hooks and filters as `UpdateOptions.hooks` and
    /// `filters` have them. Grants given are the whole answer, and `.none`
    /// runs nothing. Of a runner given, the permission and the options are
    /// taken: the hooks run are the submodule's own.
    grants: ?Grants = null,
    author: ?object.Signature = null,
    fast_forward: ?merging.FastForward = null,
    commit: ?bool = null,
    message: ?[]const u8 = null,
    signoff: ?bool = null,
    cleanup: ?message.Cleanup = null,
    allow_unrelated_histories: ?bool = null,
    conflict_style: ?merge.ConflictStyle = null,
    strategy_options: []const []const u8 = &.{},
    verify: ?bool = null,
    signing: signing_mod.Request = .{ .programs = null },
    diagnostics: ?*repo_mod.Diagnostic = null,
    blocked: ?*three_way.Blocked = null,
    /// Its paths are the submodule's own, which `UpdateOptions.refusal` names
    /// where there are any: the update stops there.
    not_put_back: ?*three_way.NotPutBack = null,
    rerere_autoupdate: ?bool = null,
    inner_messages: bool = false,
    autostash: ?bool = null,
    verify_signatures: ?bool = null,
    unverified: ?*merging.Unverified = null,
    reflog_action: ?[]const u8 = null,
};

/// How `update` rebases inside a submodule: `commit.rebase.Options`, which
/// says what each field does, but for `grants`. `onto`, `branch` and the
/// names are the update's, and are not here.
pub const RebaseOptions = struct {
    who: object.Signature,
    /// What may run, as `MergeOptions.grants` says: `null` is the update's
    /// own, and `.none` runs nothing.
    grants: ?Grants = null,
    verify: bool = true,
    signing: signing_mod.Request = .{ .programs = null },
    diagnostics: ?*repo_mod.Diagnostic = null,
    todo: ?[]const u8 = null,
    interactive: bool = false,
    autosquash: ?bool = null,
    backend: ?rebase_mod.Backend = null,
    fork_point: ?bool = null,
    default_upstream: bool = false,
    rebase_merges: ?rebase_mod.RebaseMerges = null,
    update_refs: ?bool = null,
    keep_empty: bool = true,
    empty: ?rebase_mod.Empty = null,
    reapply_cherry_picks: bool = false,
    force: bool = false,
    signoff: bool = false,
    strategy_options: []const []const u8 = &.{},
    conflict_style: ?merge.ConflictStyle = null,
    exec: []const []const u8 = &.{},
    reschedule_failed_exec: ?bool = null,
    rerere_autoupdate: ?bool = null,
    exec_output: rebase_mod.ExecOutput = .inherit,
    messages: ?*rebase_mod.Messages = null,
    blocked: ?*three_way.Blocked = null,
    reflog_action: ?[]const u8 = null,
    autostash: ?bool = null,

    /// `options` for the same rebase inside a submodule, its `grants` said.
    pub fn of(options: rebase_mod.Options) RebaseOptions {
        var nested: RebaseOptions = .{ .who = options.who, .grants = options.grants };
        inline for (@typeInfo(RebaseOptions).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "grants")) @field(nested, name) = @field(options, name);
        }
        return nested;
    }
};

/// The operation's own options made of `nested`'s fields and `grants`.
fn withGrants(comptime Options: type, nested: anytype, grants: Grants) Options {
    var options: Options = .{ .who = nested.who, .grants = grants };
    inline for (@typeInfo(@TypeOf(nested)).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "grants")) @field(options, name) = @field(nested, name);
    }
    return options;
}

/// How `update` behaves.
pub const UpdateOptions = struct {
    /// Which submodules; see `list`.
    paths: ?[]const []const u8 = null,
    /// `--init`: `init` the same submodules first.
    init: bool = false,
    /// `--recursive`: the submodules of each updated submodule too, with the
    /// same options.
    recursive: bool = false,
    /// `--force`: check out even where `HEAD` already is the commit, and
    /// discard local changes in the way.
    force: bool = false,
    /// `--checkout`, `--merge`, `--rebase` or `--no-...`: beats the
    /// configured strategy.
    strategy: ?gitmodules.Update = null,
    /// Who the line appended to each submodule's `HEAD` log says moved it.
    /// No line is written without one, because this package reads no clock
    /// and no identity, and what a merge under way in the submodule put
    /// aside stays at `MERGE_AUTOSTASH` rather than on the stash list.
    who: ?object.Signature = null,
    /// Where a missing repository or commit comes from. Without one they
    /// are `error.NotCloned` and `error.CommitMissing`.
    transport: ?*Transport = null,
    /// `--remote`: each submodule brought to its remote-tracking branch,
    /// `refs/remotes/<remote>/<branch>`, in place of the commit its
    /// superproject records: the remote git's `get_default_remote_submodule`
    /// picks and the branch `submodule.<name>.branch` names from the
    /// configuration, else from `.gitmodules`, else `HEAD`, where `.` is
    /// the branch the superproject is on.
    remote: bool = false,
    /// `--no-fetch` when false: nothing is fetched into a submodule that
    /// has a repository. A commit it lacks is `error.CommitMissing`, and
    /// `remote` takes the remote-tracking branch as it is. A submodule
    /// with none is still cloned.
    fetch: bool = true,
    /// `--jobs`: how many submodules are cloned at once, each on its own
    /// handle on the superproject, when the `Io` runs tasks beside each
    /// other; the checkouts follow one at a time, as git's do. A clone
    /// that fails is tried once more after the others, with a
    /// `submodule_clone_retried` warning, and one that fails again is the
    /// update's error, nothing checked out, as git's `update_clone` does.
    /// `null`
    /// takes `submodule.fetchJobs`, else one; 0 is one per processor (git
    /// stops on a `--jobs=0` it was handed as a bug).
    jobs: ?u32 = null,
    /// The permission to run a `!command` update, and the programs of the
    /// filters each submodule's files are written through. Without it a
    /// command is `error.UpdateCommandRefused`, a required filter
    /// `error.UnsupportedAttribute`, and any other is passed over.
    programs: ?program.Programs,
    /// Each submodule's filters: by default the drivers its own
    /// configuration names. A merge or a rebase with `grants` of its own
    /// goes by those.
    filters: FilterSource = .configured,
    /// What a `merge` update merges the commit with, as git's `git merge
    /// <commit>` inside the submodule. Without it one is
    /// `error.UnsupportedUpdate`.
    merge: ?MergeOptions = null,
    /// What a `rebase` update rebases the submodule's `HEAD` onto the
    /// commit with, as git's `git rebase <commit>` inside it. Without it
    /// one is `error.UnsupportedUpdate`.
    rebasing: ?RebaseOptions = null,
    /// git's `GIT_REFLOG_ACTION`, which a pull hands the update it runs: a
    /// checkout's line in the submodule's `HEAD` log is these words alone,
    /// where it says `checkout: moving from <a> to <b>`, and a merge's or a
    /// rebase's lines begin with them.
    reflog_action: ?[]const u8 = null,
    /// Each submodule's own hooks, run as a `hooks.Runner` made for its
    /// repository with `programs` and these options runs them, as git's
    /// `clone`, `fetch`, `checkout`, `merge` and `rebase` run them inside
    /// the submodule: `reference-transaction` is told of each ref moved, a
    /// checkout update runs `post-checkout` with the `HEAD` before it, the
    /// commit and `1`, and a merge or rebase update hands the runner to
    /// the merge or the rebase, unless that has `grants` of its own. A
    /// failed `post-checkout`
    /// leaves the submodule checked out and is `error.HookRejected`, with
    /// how it failed in `hook_failure`, as git's `checkout -q` fails the
    /// update with the hook's status. A hook that refuses, a ref's move, a
    /// merge or a rebase, is `error.HookRejected` too and stops the update
    /// there. The caller of an operation on a
    /// repository hands it a `*hooks.Runner`; a submodule's repository is
    /// opened here, so the update makes each one's. Without `programs` they
    /// are `error.ProgramsNotGranted` before anything is cloned. `null` runs
    /// none.
    hooks: ?hooks_mod.Options,
    /// Filled in when a hook fails the update, whichever runner it was run
    /// by: see `hooks`. `refusal` says in which submodule.
    hook_failure: ?*hooks_mod.Failure = null,
    /// Where what git would print as a warning goes, as values: a
    /// submodule whose clone is tried again.
    warnings: ?*warning.Warnings = null,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
    /// Every submodule the update went on past, appended: see `update`.
    failed: ?*Failed = null,
};

/// The submodules an update went on past, each with why: a checkout
/// refused for local changes in the way, or a failed `post-checkout`, as
/// git's `update_submodules` goes on past a submodule whose `git checkout`
/// failed and fails at the end.
pub const Failed = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    items: std.ArrayList(Failure) = .empty,

    pub const Failure = struct {
        err: ErrorNamespace.Error,
        refusal: Refusal,
    };

    pub fn init(gpa: Allocator) Failed {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *Failed) void {
        f.items.deinit(f.gpa);
        f.* = undefined;
    }
};

/// What `update` did.
pub const UpdateOutcome = struct {
    /// Submodules brought to their recorded commit.
    updated: u32 = 0,
    /// Submodules already at it.
    unchanged: u32 = 0,
    /// Working trees connected to a repository that was already in
    /// `modules/<name>`, as after a `deinitialize`.
    reconnected: u32 = 0,
    /// Repositories the transport cloned.
    cloned: u32 = 0,
    /// Submodules skipped: unmerged, not in `.gitmodules`, not active, or
    /// with the strategy `none`.
    skipped: u32 = 0,
};

/// `git submodule update`: bring each active submodule to the commit its
/// superproject records, or under `remote` to its remote-tracking branch.
///
/// A submodule with no working tree is connected to its repository in
/// `modules/<name>` when that is on the disk, and cloned through the
/// transport when it is not; all of those first, `jobs` at once, each
/// failed clone tried once more, and when one fails again nothing is
/// checked out, as git's `update_clone` does. What came to a submodule's
/// path while it was cloned is left as it is: a `.git`, or under `init`
/// anything, is `error.DirectoryNotEmpty`, a link in the path
/// `error.SymlinkInPath`, and the clone stays in `modules/<name>` for the
/// next update. The `checkout` strategy
/// detaches `HEAD` at the commit and checks its tree out; without `force` a
/// submodule with modified tracked content is refused rather than having it
/// carried over, which is stricter than git, which carries over what it
/// can. `merge` and `rebase` run relic's own with `UpdateOptions.merge` and
/// `rebasing`. A `!command` from the repository's own configuration runs
/// with `programs`, in the submodule, with the commit as its argument, as
/// git runs it.
///
/// A checkout refused for local changes or an untracked file in the way (an
/// ignored one is replaced, as git replaces it), or failed by its
/// `post-checkout`, is git's `git checkout` exiting 1: the update goes on
/// to the next submodule, leaves that one's own submodules be, and once
/// every one is done returns the first such error, with its refusal, each
/// appended to `UpdateOptions.failed`, as git's `update_submodules` goes on
/// and fails at the end. Anything else is what git dies on, and stops the
/// update where it is.
pub fn update(gpa: Allocator, io: Io, repo: *Repository, options: UpdateOptions) Self.Error!UpdateOutcome {
    return durability.toEnd(repo.refStore(), updateSteps, .{ gpa, io, repo, options });
}

fn updateSteps(gpa: Allocator, io: Io, repo: *Repository, options: UpdateOptions) Self.Error!UpdateOutcome {
    var outcome: UpdateOutcome = .{};
    var own: Failed = .init(gpa);
    defer own.deinit();
    const failed = options.failed orelse &own;
    const before = failed.items.items.len;
    try updateIn(gpa, io, repo, options, options.paths, "", 0, &outcome, failed);
    if (failed.items.items.len == before) return outcome;
    const first = &failed.items.items[before];
    if (options.refusal) |r| r.* = first.refusal;
    return first.err;
}

fn updateIn(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: UpdateOptions,
    paths: ?[]const []const u8,
    prefix: []const u8,
    depth: u32,
    outcome: *UpdateOutcome,
    failed: *Failed,
) Error!void {
    if (depth > max_depth) return refuse(options.refusal, prefix, "", error.NestingTooDeep);
    if (options.init) _ = try init(gpa, io, repo, .{ .paths = paths, .refusal = options.refusal });

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try list(gpa, io, repo, &index, paths);
    defer listing.deinit();

    var pending: std.ArrayList(Pending) = .empty;
    for (listing.entries) |entry| {
        const display = try join(arena, prefix, entry.path);
        const recorded = entry.recorded orelse {
            outcome.skipped += 1;
            continue;
        };
        const module = entry.module orelse {
            outcome.skipped += 1;
            continue;
        };
        const update_key = try configKey(arena, module.name, "update");
        const configured: ?gitmodules.Update = if (try configString(arena, repo.configuration(), update_key)) |text|
            gitmodules.Update.parse(text) orelse return refuse(options.refusal, display, text, error.InvalidUpdate)
        else
            module.update;
        const skip_none = if (options.strategy) |s| s == .none else (configured != null and configured.? == .none);
        if (skip_none or !try isActive(arena, repo, module.name, entry.path)) {
            outcome.skipped += 1;
            continue;
        }
        const url = try resolvedUrl(arena, io, repo, module, display, options.refusal);
        try validatePath(io, wt, entry.path, display, options.refusal, repo.settings().protect);
        // Under `extensions.submodulePathConfig` one name inside another is
        // two directories beside each other; `populate` checks the setting
        // that names the one it uses.
        if (!repo.submodulePathConfig()) try validateGitDir(arena, io, repo.gitDirectory(), module.name, display, options.refusal);
        try pending.append(arena, .{
            .path = entry.path,
            .module = module,
            .recorded = recorded,
            .url = url,
            .display = display,
            .update_key = update_key,
            .configured = configured,
            .alone = options.init,
            .just_cloned = try fs.statAt(io, wt, try arena.print("{s}/.git", .{entry.path})) == null,
        });
    }
    if (pending.items.len != 0 and options.hooks != null and options.programs == null) return error.ProgramsNotGranted;
    try populateAll(gpa, io, repo, pending.items, try jobs(repo, &listing.gitmodules, options.jobs, null), options, outcome);

    for (pending.items) |*item| try updateOne(arena, gpa, io, repo, wt, item, options, depth, outcome, failed);
}

/// One submodule of `update`'s list, its repository in place: brought to
/// its commit by its strategy, and its own submodules after it under
/// `recursive`.
fn updateOne(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    wt: Io.Dir,
    item: *const Pending,
    options: UpdateOptions,
    depth: u32,
    outcome: *UpdateOutcome,
    failed: *Failed,
) Error!void {
    if (!item.just_cloned) try correctCoreWorktree(arena, gpa, io, repo, wt, item.path);
    const display = item.display;

    var sub = try openSubmodule(gpa, io, repo, item.path, options.open);
    defer sub.deinit(io);
    var promised: ?Promised = if (options.transport) |t| .{ .gpa = gpa, .repo = &sub, .transport = t } else null;
    if (promised) |*p| try p.install(arena);
    defer if (promised) |*p| p.uninstall();
    var runner: ?hooks_mod.Runner = if (options.hooks) |hook_options| try sub.hookRunner(io, options.programs orelse return error.ProgramsNotGranted, hook_options) else null;
    defer if (runner) |*r| r.deinit();
    const hooks: ?*hooks_mod.Runner = if (runner) |*r| r else null;

    // The submodule's refs that are not known to be durable are told by the
    // superproject's command, once every submodule is done.
    var held = durability.hold(sub.refStore());
    defer held.release();
    const moved = bring(arena, gpa, io, repo, &sub, item, hooks, options, outcome, failed) catch |err| {
        if (err == error.HookRejected) if (hooks) |r| hookStopped(options, display, &r.failure);
        return err;
    };
    if (moved and options.recursive) {
        try updateIn(gpa, io, &sub, options, null, try arena.print("{s}/", .{display}), depth + 1, outcome, failed);
    }
    try durability.settled(repo.refStore(), held.settle());
}

/// `failure`, unless no hook of its runner's stopped anything, as what
/// stopped the update at the submodule `display`.
fn hookStopped(options: UpdateOptions, display: []const u8, failure: *const hooks_mod.Failure) void {
    if (failure.event().len == 0) return;
    if (options.hook_failure) |out| out.* = failure.*;
    if (options.refusal) |r| r.set(display, failure.event());
}

/// `sub`, open and with its `hooks`, brought to `item`'s commit by its
/// strategy. Whether the update goes on into its own submodules: not where
/// its checkout failed as git's exits 1, noted in `failed`.
fn bring(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    sub: *Repository,
    item: *const Pending,
    hooks: ?*hooks_mod.Runner,
    options: UpdateOptions,
    outcome: *UpdateOutcome,
    failed: *Failed,
) Error!bool {
    const display = item.display;
    var strategy: gitmodules.Update = options.strategy orelse item.configured orelse .checkout;
    if (item.just_cloned) switch (strategy) {
        .merge, .rebase, .none => strategy = .checkout,
        else => {},
    };
    const current: ?Oid = if (item.just_cloned)
        null
    else
        (try headOf(gpa, io, sub)) orelse return refuse(options.refusal, display, "HEAD", error.NoCurrentRevision);
    const target = if (options.remote) try remoteTip(arena, gpa, io, repo, sub, item, hooks, options) else item.recorded;

    if (current == null or !current.?.eql(target) or options.force) {
        var filters = try loadFilters(arena, gpa, io, sub, options.filters);
        defer if (filters) |*f| f.deinit(io);
        const using: Using = .{ .hooks = hooks, .filters = if (filters) |*f| .{ .drivers = &f.drivers } else .none };
        try ensureCommit(arena, gpa, io, repo, sub, item.module, target, display, hooks, options);
        switch (strategy) {
            .checkout => {
                var refusal: Refusal = .{};
                var own = options;
                own.refusal = &refusal;
                const ran = checkoutCommit(arena, gpa, io, sub, target, current == null or options.force, display, using, own) catch |err| switch (err) {
                    // `git checkout` exiting 1: the update goes on, past
                    // this submodule's own.
                    error.LocalModifications => {
                        try failed.items.append(gpa, .{ .err = err, .refusal = refusal });
                        return false;
                    },
                    else => {
                        if (options.refusal) |r| r.* = refusal;
                        return err;
                    },
                };
                if (ran) |failure| {
                    // As much an exit of 1.
                    if (options.hook_failure) |out| out.* = failure;
                    refusal.set(display, failure.event());
                    try failed.items.append(gpa, .{ .err = error.HookRejected, .refusal = refusal });
                    return false;
                }
            },
            .merge => try mergeCommit(arena, gpa, io, sub, target, display, using, options),
            .rebase => try rebaseOnto(arena, gpa, io, sub, target, display, using, options),
            .command => |command| try runUpdateCommand(arena, gpa, io, sub, command, target, display, item.update_key, options),
            .none => {
                outcome.skipped += 1;
                return false;
            },
        }
        outcome.updated += 1;
    } else {
        outcome.unchanged += 1;
    }
    return true;
}

/// What a submodule is brought to its commit with: its own hooks and its
/// own filters.
const Using = struct {
    hooks: ?*hooks_mod.Runner,
    filters: Through,
};

/// What a merge or a rebase inside a submodule is granted. It must not move
/// while what `grants` returns is in use.
const NestedRun = struct {
    said: Grants,
    /// Made for the submodule where `said` was given a runner.
    own: ?hooks_mod.Runner = null,

    /// `given`, or where it is `null` the update's `programs` and what
    /// `using` has.
    fn init(io: Io, sub: *Repository, given: ?Grants, using: Using, programs: ?program.Programs) Error!NestedRun {
        const said = given orelse return .{ .said = .{ .programs = programs, .hooks = using.hooks, .filters = using.filters } };
        return .{ .said = said, .own = try lent_runner.ownRunner(io, sub, said.hooks) };
    }

    fn deinit(n: *NestedRun) void {
        if (n.own) |*own| own.deinit();
        n.* = undefined;
    }

    fn grants(n: *NestedRun) Grants {
        var each = n.said;
        if (n.own) |*own| each.hooks = own;
        return each;
    }

    /// Hand the caller's runner what its hooks said.
    fn report(n: *NestedRun) Error!void {
        try lent_runner.takeOutput(&n.own, n.said.hooks);
    }

    /// The merge or the rebase of the submodule `display` failed with
    /// `err`: what is returned, once the caller has been told what its
    /// hooks said and which one stopped it.
    fn stopped(n: *NestedRun, options: UpdateOptions, display: []const u8, err: Error) Error {
        lent_runner.takeFailure(&n.own, n.said.hooks) catch |e| return e;
        if (err == error.HookRejected) if (n.grants().hooks) |r| hookStopped(options, display, &r.failure);
        return err;
    }
};

/// A submodule `update` brings to its commit, as its first pass over the
/// list finds it.
const Pending = struct {
    path: []const u8,
    module: *const gitmodules.Submodule,
    recorded: Oid,
    url: []const u8,
    display: []const u8,
    update_key: []const u8,
    configured: ?gitmodules.Update,
    /// No working tree yet: `populate` gives it one.
    just_cloned: bool,
    /// Whether nothing but a `.git` may stand at the path once it is cloned.
    alone: bool,
    /// What `populate` did beside the others.
    beside: Beside = .{},

    const Beside = struct {
        populated: Populated = .reconnected,
        failed: ?Error = null,
        refusal: Refusal = .{},
    };
};

/// How a submodule got its repository.
const Populated = enum { reconnected, cloned };

/// git's `update_clone`: each submodule with no working tree given its
/// repository, `jobs` at once when there are several and the `Io` runs
/// tasks beside each other, each on its own handle on the superproject.
/// The first failure in the order listed is the one returned.
fn populateAll(gpa: Allocator, io: Io, repo: *Repository, pending: []Pending, count: u32, options: UpdateOptions, outcome: *UpdateOutcome) Error!void {
    var cloning: std.ArrayList(*Pending) = .empty;
    defer cloning.deinit(gpa);
    for (pending) |*item| if (item.just_cloned) try cloning.append(gpa, item);
    // git's `update_clone`: every submodule is cloned once, one whose clone
    // failed is tried once more after the others, and when one fails a
    // second time nothing is checked out.
    try populateRound(gpa, io, repo, cloning.items, count, options);
    var again: std.ArrayList(*Pending) = .empty;
    defer again.deinit(gpa);
    for (cloning.items) |item| {
        const err = item.beside.failed orelse {
            tally(outcome, item.beside.populated);
            continue;
        };
        switch (err) {
            // Not the clone failing: the update was stopped.
            error.Canceled, error.OutOfMemory => return err,
            // Nor these: what stands at the path stands there still, and a
            // second round finds the clone made and does not look for files.
            error.DirectoryNotEmpty, error.SymlinkInPath => {
                if (options.refusal) |r| r.* = item.beside.refusal;
                return err;
            },
            else => {},
        }
        try warning.note(options.warnings, .{ .submodule_clone_retried = item.path });
        item.beside = .{};
        try again.append(gpa, item);
    }
    try populateRound(gpa, io, repo, again.items, count, options);
    for (again.items) |item| if (item.beside.failed) |err| {
        if (options.refusal) |r| r.* = item.beside.refusal;
        return err;
    };
    for (again.items) |item| tally(outcome, item.beside.populated);
}

/// `populate` for each of `items`, `count` at a time on tasks of their
/// own when there are several, with what each did or why it failed kept
/// in it.
fn populateRound(gpa: Allocator, io: Io, repo: *Repository, items: []const *Pending, count: u32, options: UpdateOptions) Io.Cancelable!void {
    if (count > 1 and items.len > 1) {
        var group: Io.Group = .init;
        defer group.cancel(io);
        var started: usize = 0;
        for (items) |item| {
            group.concurrent(io, populateBeside, .{ gpa, io, repo, item, options }) catch {
                // Run here, on the caller's task: a cancel it met is the
                // caller's, and stops the round.
                populateBeside(gpa, io, repo, item, options);
                try stopped(item);
            };
            started += 1;
            if (started == count) {
                try group.await(io);
                started = 0;
            }
        }
        try group.await(io);
        return;
    }
    for (items) |item| {
        populateKept(gpa, io, repo, item, options, false);
        try stopped(item);
    }
}

/// A cancel `item` met on the caller's task, returned: the items after it
/// are not populated. Any other failure stays the item's.
fn stopped(item: *const Pending) Io.Cancelable!void {
    if (item.beside.failed) |err| if (err == error.Canceled) return error.Canceled;
}

fn tally(outcome: *UpdateOutcome, populated: Populated) void {
    switch (populated) {
        .reconnected => outcome.reconnected += 1,
        .cloned => outcome.cloned += 1,
    }
}

/// `populate` on a task of its own, on a handle of its own on the
/// superproject.
fn populateBeside(gpa: Allocator, io: Io, repo: *Repository, item: *Pending, options: UpdateOptions) void {
    var again = repo.openAgain(io) catch |err| {
        item.beside.failed = err;
        return;
    };
    defer again.deinit(io);
    populateKept(gpa, io, &again, item, options, true);
}

/// `populate`, with what it did or why it failed, and its refusal, kept
/// in `item`.
fn populateKept(gpa: Allocator, io: Io, repo: *Repository, item: *Pending, options: UpdateOptions, beside: bool) void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    var own = options;
    own.refusal = &item.beside.refusal;
    item.beside.populated = populate(arena_instance.allocator(), gpa, io, repo, item, own, beside) catch |err| {
        item.beside.failed = err;
        return;
    };
}

/// Give a submodule with no working tree its repository: the one already
/// in `modules/<name>`, with its stale index removed as git removes it, or
/// one the transport clones there, `beside` others when it is. A clone that
/// fails leaves nothing there for the next to take for a repository. Nobody
/// holds the path while the clone runs, so it is looked at once more before
/// anything is written there.
fn populate(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, item: *const Pending, options: UpdateOptions, beside: bool) Error!Populated {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const display = item.display;
    const url = item.url;
    const where = try moduleDir(arena, io, repo, item.module.name, display, options.refusal);
    const target = where.path;
    // An add that is finished has the `.git` of the one that stopped; for
    // any other there is none.
    const pointed = try gitfile.read(arena, io, wt, try arena.print("{s}/.git", .{item.path}));
    var populated: Populated = .reconnected;
    var module_dir: Io.Dir = blk: {
        if (disk_names.openDir(io, where.base.get(), target, .{})) |dir| {
            const is_git = discover.directory.isGitDirectory(io, dir) catch |err| {
                dir.close(io);
                return err;
            };
            if (is_git) {
                dir.deleteFile(io, "index") catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => |e| {
                        dir.close(io);
                        return e;
                    },
                };
                break :blk dir;
            }
            dir.close(io);
        } else |err| if (err == error.Canceled) return error.Canceled;
        const transport = options.transport orelse return refuse(options.refusal, display, url, error.NotCloned);
        if (!try gitmodules.checkUrl(gpa, url)) return refuse(options.refusal, display, url, error.DisallowedUrl);
        // git's `clone_submodule` under `--init`: a path that is there and
        // is not an empty directory is not cloned into.
        if (options.init and !try emptyOrAbsent(io, wt, item.path)) return refuse(options.refusal, display, url, error.DirectoryNotEmpty);
        const was_empty = try emptyOrAbsent(io, where.base.get(), target);
        try fs.makeDirs(io, where.base.get(), target, repo.sharedPermissions());
        errdefer if (was_empty) fs.removeLeftoverTree(io, where.base.get(), target);
        const dir = try disk_names.openDir(io, where.base.get(), target, .{ .iterate = true });
        errdefer dir.close(io);
        transport.clone(gpa, io, .{ .url = url, .git_dir = .of(dir), .within = .{ .name = item.module.name, .superproject = repo }, .beside = beside, .hooks = options.hooks }) catch |err| switch (err) {
            error.TransportFailed => return refuse(options.refusal, display, url, error.TransportFailed),
            else => |e| return e,
        };
        if (!try discover.directory.isGitDirectory(io, dir)) return refuse(options.refusal, display, url, error.TransportFailed);
        populated = .cloned;
        break :blk dir;
    };
    defer module_dir.close(io);

    if (disk_names.tooLong(item.path)) return error.NameTooLong;
    try validatePath(io, wt, item.path, display, options.refusal, repo.settings().protect);
    try wt.createDirPath(io, item.path);
    var work = try disk_names.openDir(io, wt, item.path, .{});
    defer work.close(io);
    if (try fs.statAt(io, work, ".git") != null) {
        const now = try gitfile.read(arena, io, work, ".git");
        const same = pointed != null and now != null and std.mem.eql(u8, pointed.?, now.?);
        if (!same) return refuse(options.refusal, display, ".git", error.DirectoryNotEmpty);
    }
    if (item.alone and populated == .cloned) if (try besideGit(arena, io, work, ".")) |name| return refuse(options.refusal, display, name, error.DirectoryNotEmpty);
    try connect(arena, io, repo, work, try fs.realPathAlloc(arena, io, work, "."), module_dir, try fs.realPathAlloc(arena, io, module_dir, "."));
    return populated;
}

/// A submodule about to be added, and what `add` does in it: the rest of
/// `add` is the superproject's index and settings.
pub const Placing = struct {
    path: []const u8,
    name: []const u8,
    /// Where it is cloned from: what `reachedAt` gives.
    url: []const u8,
    /// `-b`: the branch to make at `origin/<branch>` and check out, in place
    /// of the remote's own.
    branch: ?[]const u8 = null,
    /// `--force`: take the repository `modules/<name>` already holds.
    reuse: bool = false,
    /// Who the lines in the submodule's logs say moved its branch.
    who: object.Signature,

    /// How `place` came by the submodule's repository.
    pub const Placed = enum {
        /// The transport cloned it.
        cloned,
        /// It was in `modules/<name>` already.
        reactivated,
    };

    /// The url a submodule given `module.url` is reached at, which is that
    /// url or one relative to the superproject's own resolved against it,
    /// once its path is found fit to be one. The result is `arena`'s.
    pub fn reachedAt(arena: Allocator, io: Io, repo: *Repository, module: PathUrl, refusal: ?*Refusal) Self.Error![]const u8 {
        const wt = repo.workDirectory() orelse return error.BareRepository;
        const url = try moduleUrl(arena, io, repo, &.{ .name = "", .url = module.url }, null, module.path, refusal);
        try validatePath(io, wt, module.path, module.path, refusal, repo.settings().protect);
        return if (url.ptr == module.url.ptr) arena.dupe(u8, url) else url;
    }

    /// git's `create_default_gitdir_config`: under
    /// `extensions.submodulePathConfig` the submodule given a
    /// `submodule.<name>.gitdir` if it has none. Without the extension
    /// nothing.
    pub fn nameGitDir(placing: Placing, gpa: Allocator, io: Io, repo: *Repository) Self.Error!void {
        if (!repo.submodulePathConfig()) return;
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var edits: LocalEdits = .{ .arena = arena };
        try setDefaultGitDir(arena, io, repo, placing.name, &edits);
        try edits.commit(io, repo);
    }

    /// The repository at the path, if it is one of the superproject's own
    /// `modules`, or where a `submodule.<name>.gitdir` says one is, and has
    /// no index: a `place` that failed left it there, under this name or
    /// another, its branch made or not, as `place` writes the index last.
    /// `null` for one made otherwise, which is its maker's and is
    /// taken as it is. The result is `arena`'s.
    pub fn unfinished(placing: Placing, arena: Allocator, gpa: Allocator, io: Io, repo: *Repository) Self.Error!?Unfinished {
        const wt = repo.workDirectory() orelse return error.BareRepository;
        var found = try gitlink.open(gpa, io, wt, placing.path) orelse return null;
        defer found.deinit(io);
        if (try fs.statAt(io, found.gitDirectory(), "index") != null) return null;
        const at = try fs.realPathAlloc(arena, io, found.gitDirectory(), ".");
        const own = try fs.realPathAlloc(arena, io, repo.gitDirectory(), ".");
        const rest = std.mem.cutPrefix(u8, at, own) orelse "";
        const git_dir = if (std.mem.startsWith(u8, rest, "/modules/"))
            rest[1..]
        else if (try isConfiguredDir(io, repo, found.gitDirectory())) at else return null;
        return .{ .git_dir = git_dir, .beside = try besideGit(arena, io, wt, placing.path) };
    }

    /// A clone whose checkout did not end.
    pub const Unfinished = struct {
        /// From the superproject's git directory, and whole where it is not
        /// in that one's `modules`.
        git_dir: []const u8,
        /// Something at the path beside its `.git`, which nobody can tell
        /// from a person's own: a checkout there might write over it.
        beside: ?[]const u8,
    };

    /// git's `add_submodule` where nothing is at the path: the submodule's
    /// repository cloned into `modules/<name>` or taken from there,
    /// connected to a working tree at the path, and its branch checked out
    /// there. Of `options` this reads what an update of one submodule does;
    /// which and how is `placing`'s to say. Nothing is written in the
    /// superproject but the repository and the working tree, which stay
    /// where a later step fails, as git leaves them. A file or a `.git`
    /// somebody put at the path while the clone ran is
    /// `error.DirectoryNotEmpty`, and a link put above it
    /// `error.SymlinkInPath`, with nothing written there; git writes over
    /// the file.
    pub fn place(placing: Placing, gpa: Allocator, io: Io, repo: *Repository, options: UpdateOptions) Self.Error!Placed {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        if (options.hooks != null and options.programs == null) return error.ProgramsNotGranted;
        const where = try moduleDir(arena, io, repo, placing.name, placing.path, options.refusal);
        if (!placing.reuse and try fs.statAt(io, where.base.get(), where.path) != null) return refuse(options.refusal, placing.path, where.path, error.GitDirExists);

        const module: gitmodules.Submodule = .{ .name = placing.name, .path = placing.path, .url = placing.url };
        const item: Pending = .{
            .path = placing.path,
            .module = &module,
            .recorded = Oid.zero(repo.objectFormat()),
            .url = placing.url,
            .display = placing.path,
            .update_key = "",
            .configured = null,
            .just_cloned = true,
            .alone = true,
        };
        const populated = try populate(arena, gpa, io, repo, &item, options, false);

        var sub = try openSubmodule(gpa, io, repo, placing.path, options.open);
        defer sub.deinit(io);
        var promised: ?Promised = if (options.transport) |t| .{ .gpa = gpa, .repo = &sub, .transport = t } else null;
        if (promised) |*p| try p.install(arena);
        defer if (promised) |*p| p.uninstall();
        var runner: ?hooks_mod.Runner = if (options.hooks) |hook_options| try sub.hookRunner(io, options.programs orelse return error.ProgramsNotGranted, hook_options) else null;
        defer if (runner) |*r| r.deinit();
        const hooks: ?*hooks_mod.Runner = if (runner) |*r| r else null;
        var held = durability.hold(sub.refStore());
        defer held.release();
        // Again: the clone took its time, and the checkout writes over what
        // is there.
        if (try besideGit(arena, io, repo.workDirectory() orelse return error.BareRepository, placing.path)) |file| return refuse(options.refusal, placing.path, file, error.DirectoryNotEmpty);
        checkoutPlaced(arena, gpa, io, &sub, placing, hooks, options) catch |err| {
            if (err == error.HookRejected) if (hooks) |r| hookStopped(options, placing.path, &r.failure);
            return err;
        };
        try durability.settled(repo.refStore(), held.settle());
        return switch (populated) {
            .cloned => .cloned,
            .reconnected => .reactivated,
        };
    }
};

/// `git checkout -f -q [-B <branch> origin/<branch>]` in the submodule
/// `Placing.place` has put in its place. The branch is made and `HEAD` put on
/// it before the files are written and the index with them, where git does it
/// after: a submodule with an index then has the commit it was asked for, and
/// one that stopped on the way has none, by which `Placing.unfinished` knows
/// it.
fn checkoutPlaced(arena: Allocator, gpa: Allocator, io: Io, sub: *Repository, placing: Placing, hooks: ?*hooks_mod.Runner, options: UpdateOptions) Error!void {
    const before = try headOf(gpa, io, sub);
    const tracking: ?[]const u8 = if (placing.branch) |branch| try arena.print("refs/remotes/origin/{s}", .{branch}) else null;
    const commit = if (tracking) |ref| commit: {
        break :commit try sub.refStore().readOid(gpa, io, ref) orelse return refuse(options.refusal, placing.path, ref, error.NoRemoteRevision);
    } else before orelse return refuse(options.refusal, placing.path, "HEAD", error.NoCurrentRevision);
    var filters = try loadFilters(arena, gpa, io, sub, options.filters);
    defer if (filters) |*f| f.deinit(io);
    const using: Using = .{ .hooks = hooks, .filters = if (filters) |*f| .{ .drivers = &f.drivers } else .none };
    if (placing.branch) |branch| {
        var hex: [hash.max_hex_len]u8 = undefined;
        const from: []const u8 = try sub.refStore().currentBranch(arena, io) orelse if (before) |old| old.hex(&hex) else "HEAD";
        var made = try branch_mod.create(gpa, io, sub, .{
            .name = branch,
            // Whole: a tag may be named `origin/<branch>` too.
            .start = tracking.?,
            .start_name = try arena.print("origin/{s}", .{branch}),
        }, .{ .who = placing.who, .force = true, .checked_out = true, .hooks = hooks });
        made.deinit();
        try head_mod.attach(io, sub, try arena.print("refs/heads/{s}", .{branch}), before, .{
            .who = placing.who,
            .message = try arena.print("checkout: moving from {s} to {s}", .{ from, branch }),
            .hooks = hooks,
        });
    }
    try takeFiles(gpa, io, sub, commit, true, placing.path, using, options);
    const failure = try concludeCheckout(io, sub, .{ .old = before, .new = commit, .who = placing.who }, using) orelse return;
    if (options.hook_failure) |out| out.* = failure;
    return refuse(options.refusal, placing.path, failure.event(), error.HookRejected);
}

/// git's `update_submodule` under `--remote`: what the submodule's
/// remote-tracking branch names, once `fetch` has fetched from its
/// default remote as git's plain `fetch` there does.
fn remoteTip(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, sub: *Repository, item: *const Pending, runner: ?*hooks_mod.Runner, options: UpdateOptions) Error!Oid {
    const remote = try moduleRemote(arena, io, repo, sub, item.module);
    const branch = try remoteBranch(arena, io, repo, item.module, item.display, options.refusal);
    const ref = try arena.print("refs/remotes/{s}/{s}", .{ remote, branch });
    if (options.fetch) {
        const transport = options.transport orelse return refuse(options.refusal, item.display, ref, error.NotFetched);
        const from = try defaultRemote(arena, io, sub);
        transport.fetch(gpa, io, .{ .repo = sub, .remote = from, .hooks = runner }) catch |err| switch (err) {
            error.TransportFailed => return refuse(options.refusal, item.display, from, error.TransportFailed),
            else => |e| return e,
        };
        try sub.objectDatabase().refresh(io);
    }
    return try sub.refStore().readOid(gpa, io, ref) orelse refuse(options.refusal, item.display, ref, error.NoRemoteRevision);
}

/// git's `remote_submodule_branch`: `submodule.<name>.branch` from the
/// configuration, else from `.gitmodules`, else `HEAD`; `.` is the branch
/// the superproject is on.
fn remoteBranch(arena: Allocator, io: Io, repo: *Repository, module: *const gitmodules.Submodule, display: []const u8, refusal: ?*Refusal) Error![]const u8 {
    const branch = try configString(arena, repo.configuration(), try configKey(arena, module.name, "branch")) orelse module.branch orelse return "HEAD";
    if (!std.mem.eql(u8, branch, ".")) return branch;
    return try repo.refStore().currentBranch(arena, io) orelse refuse(refusal, display, "HEAD", error.NoSuperprojectBranch);
}

/// How many submodules a fetch fetches at once: `explicit` (git's
/// `--jobs`), else `submodule.fetchJobs` from the configuration, then from
/// `.gitmodules`, else `fetch.parallel`; 0 is one per processor.
pub fn fetchJobs(repo: *Repository, modules: *const Gitmodules, explicit: ?u32) Self.Error!u32 {
    return jobs(repo, modules, explicit, "fetch.parallel");
}

/// How many submodules are worked on at once: `explicit` (git's `--jobs`),
/// else `submodule.fetchJobs` from the configuration, then from
/// `.gitmodules`, else the setting `fallback` names when it is given, else
/// one; 0 is one per processor.
fn jobs(repo: *Repository, modules: *const Gitmodules, explicit: ?u32, fallback: ?[]const u8) Self.Error!u32 {
    const config = repo.configuration();
    // git's `parse_submodule_fetchjobs` and `fetch.parallel`: an `int`,
    // refused below zero.
    const count: c_int = if (explicit) |j| std.math.cast(c_int, j) orelse std.math.maxInt(c_int) else if (config.find("submodule.fetchjobs") != null)
        config.getInt(c_int, "submodule.fetchjobs", 1) catch return error.InvalidFetchJobs
    else if (modules.fetch_jobs) |text|
        config_mod.parseInteger(c_int, text) catch return error.InvalidFetchJobs
    else if (fallback) |key|
        config.getInt(c_int, key, 1) catch return error.InvalidFetchJobs
    else
        1;
    if (count == 0) return std.math.cast(u32, std.Thread.getCpuCount() catch 1) orelse std.math.maxInt(u32);
    return std.math.cast(u32, count) orelse error.InvalidFetchJobs;
}

/// The first thing in the directory `path` that is not its `.git`.
fn besideGit(arena: Allocator, io: Io, wt: Io.Dir, path: []const u8) Error!?[]const u8 {
    var dir = try disk_names.openDir(io, wt, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (!std.mem.eql(u8, entry.name, ".git")) return try arena.dupe(u8, entry.name);
    return null;
}

/// Whether `path` is not there, a file above it included, or is a directory
/// with nothing in it.
fn emptyOrAbsent(io: Io, wt: Io.Dir, path: []const u8) Error!bool {
    const st = (try fs.statAt(io, wt, path)) orelse return true;
    if (st.kind != .directory) return false;
    var dir = try disk_names.openDir(io, wt, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    return try it.next(io) == null;
}

/// git's `ensure_core_worktree`: a `core.worktree` a submodule's
/// repository already carries is rewritten to point at where the working
/// tree is now, which is what keeps a superproject's worktrees sharing one
/// repository per submodule working.
fn correctCoreWorktree(arena: Allocator, gpa: Allocator, io: Io, repo: *const Repository, wt: Io.Dir, path: []const u8) Error!void {
    var found = (try gitlink.open(gpa, io, wt, path)) orelse return;
    defer found.deinit(io);
    var config = try config_mod.Config.openFile(gpa, io, .{ .dir = .of(found.commonDirectory()), .sub_path = "config" }, .{ .level = .local });
    defer config.deinit();
    if (config.get("core.worktree") == null) return;
    var work = try disk_names.openDir(io, wt, path, .{});
    defer work.close(io);
    const wanted = try gitfile.relativePath(arena, try fs.realPathAlloc(arena, io, work, "."), try fs.realPathAlloc(arena, io, found.gitDirectory(), "."));
    const now = try configString(arena, &config, "core.worktree");
    if (now != null and std.mem.eql(u8, now.?, wanted)) return;
    try setCoreWorktree(io, repo, found.commonDirectory(), wanted);
}

/// Make sure the submodule's repository has `commit`, fetching it through
/// the transport when there is one and `fetch` is on.
fn ensureCommit(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, sub: *Repository, module: *const gitmodules.Submodule, commit: Oid, display: []const u8, runner: ?*hooks_mod.Runner, options: UpdateOptions) Error!void {
    if (try sub.objectDatabase().exists(io, commit)) return;
    var hex: [hash.max_hex_len]u8 = undefined;
    const transport = (if (options.fetch) options.transport else null) orelse return refuse(options.refusal, display, commit.hex(&hex), error.CommitMissing);
    const remote = try moduleRemote(arena, io, repo, sub, module);
    transport.fetch(gpa, io, .{ .repo = sub, .remote = remote, .want = commit, .hooks = runner }) catch |err| switch (err) {
        error.TransportFailed => return refuse(options.refusal, display, remote, error.TransportFailed),
        else => |e| return e,
    };
    try sub.objectDatabase().refresh(io);
    if (!try sub.objectDatabase().exists(io, commit)) return refuse(options.refusal, display, commit.hex(&hex), error.CommitMissing);
}

/// `git checkout -q [-f] <commit>` inside the submodule: its index and
/// working tree become the commit's tree and its `HEAD` is detached there.
/// A `post-checkout` that failed, which leaves it checked out, is returned:
/// `git checkout` exits 1 on that one, and dies on a hook that refuses to
/// have `HEAD` moved, which is `error.HookRejected`.
fn checkoutCommit(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    sub: *Repository,
    commit: Oid,
    force: bool,
    display: []const u8,
    using: Using,
    options: UpdateOptions,
) Error!?hooks_mod.Failure {
    try takeFiles(gpa, io, sub, commit, force, display, using, options);

    var hex: [hash.max_hex_len]u8 = undefined;
    var from_hex: [hash.max_hex_len]u8 = undefined;
    const before = try headOf(gpa, io, sub);
    const from: []const u8 = if (try sub.refStore().currentBranch(arena, io)) |branch|
        branch
    else if (before) |old|
        try arena.dupe(u8, old.hex(&from_hex))
    else
        "HEAD";
    var tx = sub.beginRefs(using.hooks);
    defer tx.deinit(io);
    // A submodule is left on a detached `HEAD`, as `git submodule update`
    // leaves it, not with its branch moved.
    try tx.change("HEAD", .{ .direct = commit }, .any, .{ .no_deref = true });
    const log: ?refs_mod.LogMessage = if (options.who) |who| .{
        .who = who,
        .message = options.reflog_action orelse try arena.print("checkout: moving from {s} to {s}", .{ from, commit.hex(&hex) }),
        .policy = sub.reflogPolicy(),
    } else null;
    try tx.commit(io, log);
    return concludeCheckout(io, sub, .{ .old = before, .new = commit, .who = options.who }, using);
}

/// Where a checkout moved `HEAD` from and to, and who moved it.
const Moved = struct { old: ?Oid, new: Oid, who: ?object.Signature };

/// The end of a `git checkout` that moved `HEAD`: what was under way in the
/// submodule is over, and a `post-checkout` that failed is returned.
fn concludeCheckout(io: Io, sub: *Repository, moved: Moved, using: Using) Error!?hooks_mod.Failure {
    try under_way.endAll(io, sub, .{ .who = moved.who, .hooks = using.hooks });
    const runner = using.hooks orelse return null;
    return (try runner.postCheckout(io, moved.old orelse Oid.zero(sub.objectFormat()), moved.new, .branch)).failure;
}

/// The submodule's index and working tree made `commit`'s tree, `HEAD` left
/// where it is.
fn takeFiles(
    gpa: Allocator,
    io: Io,
    sub: *Repository,
    commit: Oid,
    force: bool,
    display: []const u8,
    using: Using,
    options: UpdateOptions,
) Error!void {
    const work = sub.workDirectory() orelse return error.BareRepository;
    const tree = try sub.commitTree(io, commit);
    var locked_index = try sub.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    var state = try sub.loadWorktree(io, .{ .filters = using.filters });
    defer state.deinit(io);
    const rules = state.rules();
    var left_out: three_way.LeftOut = try .read(gpa, io, sub);
    defer left_out.deinit();
    _ = try sparse_checkout.unmarkPresent(io, sub, index);

    if (!force) {
        var current = try worktree.status(gpa, io, work, .{ .index = index, .db = sub.objectDatabase() }, .{
            .rules = rules,
            .head_tree = try sub.headTree(io),
            .untracked = .no,
            .programs = options.programs,
        });
        defer current.deinit();
        for (current.entries) |entry| {
            // A submodule of the submodule is not checked out with it, so
            // its state is not a change in the way.
            if (entry.submodule != null and entry.staged == .unmodified and !entry.conflicted) continue;
            if (entry.unstaged == .untracked or entry.unstaged == .ignored) continue;
            return refuse(options.refusal, display, entry.path, error.LocalModifications);
        }
    }

    var refusal: worktree.Refusal = .{};
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    // `git checkout`, or with `--force` `git checkout -f`, as git's
    // submodule update runs it.
    const mode: worktree.CheckoutMode = if (force) .force else .{ .switch_from = try sub.headTree(io) };
    _ = worktree.checkout(gpa, io, work, .{ .index = index, .db = sub.objectDatabase(), .tree = tree, .mode = mode }, .{
        .rules = rules,
        .obstructions = &obstructions,
        .refusal = &refusal,
        .left_out = left_out.forCheckout(),
        .programs = options.programs,
    }) catch |err| switch (err) {
        error.LocalChangesWouldBeOverwritten, error.UntrackedWouldBeOverwritten => return refuse(options.refusal, display, obstructions.first() orelse "", error.LocalModifications),
        error.UnsafePath => return refuse(options.refusal, display, refusal.path(), error.UnsafePath),
        else => |e| return e,
    };
    try locked_index.commit(io);
}

/// `git merge <commit>` inside the submodule, with `UpdateOptions.merge`:
/// the commit named by its full name, as git names it.
fn mergeCommit(arena: Allocator, gpa: Allocator, io: Io, sub: *Repository, commit: Oid, display: []const u8, using: Using, options: UpdateOptions) Error!void {
    const asked = options.merge orelse return refuse(options.refusal, display, "merge", error.UnsupportedUpdate);
    var allowed: NestedRun = try .init(io, sub, asked.grants, using, options.programs);
    defer allowed.deinit();
    var given = withGrants(merging.Options, asked, allowed.grants());
    given.reflog_action = options.reflog_action orelse given.reflog_action;
    var hex: [hash.max_hex_len]u8 = undefined;
    const name = try arena.dupe(u8, commit.hex(&hex));
    var outcome = merging.start(gpa, io, sub, .{ .oid = commit, .name = name, .kind = .commit }, given) catch |err| {
        if (options.refusal) |r| if (given.not_put_back) |left| if (left.paths.items.len != 0) r.set(display, "");
        return allowed.stopped(options, display, err);
    };
    defer outcome.deinit();
    try allowed.report();
    if (outcome.result == .conflicted) return refuse(options.refusal, display, name, error.MergeStopped);
}

/// `git rebase <commit>` inside the submodule, with
/// `UpdateOptions.rebasing`: its `HEAD`, on a branch or detached, onto the
/// commit, which is its upstream too.
fn rebaseOnto(arena: Allocator, gpa: Allocator, io: Io, sub: *Repository, commit: Oid, display: []const u8, using: Using, options: UpdateOptions) Error!void {
    const asked = options.rebasing orelse return refuse(options.refusal, display, "rebase", error.UnsupportedUpdate);
    var allowed: NestedRun = try .init(io, sub, asked.grants, using, options.programs);
    defer allowed.deinit();
    var given = withGrants(rebase_mod.Options, asked, allowed.grants());
    given.reflog_action = options.reflog_action orelse given.reflog_action;
    var outcome = rebase_mod.start(gpa, io, sub, commit, given) catch |err|
        return allowed.stopped(options, display, err);
    defer outcome.deinit();
    try allowed.report();
    var hex: [hash.max_hex_len]u8 = undefined;
    if (outcome.result == .stopped) return refuse(options.refusal, display, try arena.dupe(u8, commit.hex(&hex)), error.RebaseStopped);
}

/// The variables git clears before it runs a program in another
/// repository, so the program sees the submodule and not the superproject.
const local_repo_env = [_][]const u8{
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG",     "GIT_OBJECT_DIRECTORY",
    "GIT_DIR",                          "GIT_WORK_TREE",  "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",                   "GIT_INDEX_FILE", "GIT_NO_REPLACE_OBJECTS",
    "GIT_REPLACE_REF_BASE",             "GIT_PREFIX",     "GIT_SHALLOW_FILE",
    "GIT_COMMON_DIR",
};

/// Run a `!command` update: the command split at whitespace, the commit
/// after it, through `sh` as git hands a configured command to it, in the
/// submodule's working tree.
fn runUpdateCommand(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    sub: *Repository,
    command: []const u8,
    commit: Oid,
    display: []const u8,
    setting: []const u8,
    options: UpdateOptions,
) Error!void {
    const programs = options.programs orelse return refuse(options.refusal, display, setting, error.UpdateCommandRefused);
    var argv: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, command, " \t\n");
    while (words.next()) |word| try argv.append(arena, word);
    var hex: [hash.max_hex_len]u8 = undefined;
    try argv.append(arena, try arena.dupe(u8, commit.hex(&hex)));
    var outcome = try program.run(gpa, io, programs, .{
        .argv = argv.items,
        .shell = true,
        .cwd = .{ .dir = .of(sub.workDirectory() orelse return error.BareRepository) },
        .unset = &local_repo_env,
        .stderr = .inherit,
    }, .{});
    defer outcome.deinit(gpa);
    if (!outcome.succeeded()) return refuse(options.refusal, display, command, error.UpdateCommandFailed);
}

//=========================================================================
// --recurse-submodules
//=========================================================================

/// What a `Mover` moves submodules with.
pub const MoverOptions = struct {
    /// Who the line in each submodule's `HEAD` log says moved it. No line
    /// is written without one, because this package reads no clock and no
    /// identity.
    who: ?object.Signature = null,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    /// The permission to run the filters a submodule's files are written
    /// through. `null` passes over those that are not required.
    programs: ?program.Programs,
    /// The superproject's runner: each submodule moved runs its own hooks
    /// with the same permission and options, `reference-transaction` told of
    /// its `HEAD`. `null` runs none.
    hooks: ?*hooks_mod.Runner,
    /// Each submodule's filters: by default the drivers its own
    /// configuration names.
    filters: FilterSource = .configured,
    refusal: ?*Refusal = null,
};

/// Why a `Mover` refused a move: a submodule's reason or its checkout's.
pub const MoveError = Error || three_way.Error;

/// git's `submodule_move_head`: what moves a submodule when a checkout, a
/// reset or a merge under `--recurse-submodules` writes or removes its
/// gitlink. `submodules` is what `worktree.engine.Rules.submodules`,
/// `reset.Options.submodules` and `three_way.Options.submodules` take.
///
/// Only an active submodule moves, and one moved from a commit only where
/// it is populated. Unforced, a submodule whose index has changes staged
/// against its `HEAD` is `error.DirtyIndex`, and its checkout moves as
/// `read-tree -m -u` moves one, refusing to lose its work; forced, as
/// `read-tree --reset -u`. Its `HEAD` is then detached at the new commit;
/// or, when the gitlink goes, its `.git` file goes, its directory once
/// empty, and its repository's `core.worktree`. A `.git` directory in its
/// working tree is absorbed into the superproject's `modules` first. Its
/// own submodules move with it, by a mover of its own.
///
/// A submodule that comes into being is made from its repository in
/// `modules`, which must be there with the commit: git, without one, dies
/// halfway through the checkout; this refuses the move before anything is
/// written, as `error.NotCloned` or `error.CommitMissing`.
pub const Mover = struct {
    gpa: Allocator,
    /// The superproject.
    repo: *Repository,
    /// The superproject's index as the update has it, which `.gitmodules`
    /// is read from where the working tree has none.
    index: *const Index,
    options: MoverOptions,
    /// Where the superproject is, from the top one, `/`-terminated.
    prefix: []const u8 = "",
    depth: u32 = 0,
    /// Why the last refused move was refused. `options.refusal` says which
    /// submodule.
    failure: ?MoveError = null,
    interface: worktree.SubmoduleMover = .{ .vtable = &.{ .move = moveFn } },

    /// What an update moves its submodules with. The mover must not move
    /// once this is handed out.
    pub fn submodules(m: *Mover) *worktree.SubmoduleMover {
        return &m.interface;
    }

    fn moveFn(interface: *worktree.SubmoduleMover, io: Io, request: worktree.SubmoduleMove) worktree.Error!void {
        const m: *Mover = @fieldParentPtr("interface", interface);
        m.move(io, request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // A nested mover's, already recorded here.
            error.SubmoduleNotUpdated => return error.SubmoduleNotUpdated,
            else => |e| {
                m.failure = e;
                return error.SubmoduleNotUpdated;
            },
        };
    }

    fn move(m: *Mover, io: Io, request: worktree.SubmoduleMove) MoveError!void {
        if (m.depth > max_depth) return error.NestingTooDeep;
        var arena_instance: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const repo = m.repo;
        const wt = repo.workDirectory() orelse return error.BareRepository;
        const display = try join(arena, m.prefix, request.path);
        errdefer if (m.options.refusal) |r| {
            if (r.path().len == 0) r.set(display, "");
        };

        var modules = try loadGitmodules(m.gpa, io, repo, m.index);
        defer modules.deinit();
        const module = modules.byPath(request.path) orelse return;
        if (!try isActive(arena, repo, module.name, request.path)) return;
        try validatePath(io, wt, request.path, display, m.options.refusal, repo.settings().protect);
        if (request.from != .none and !try gitlink.isRepository(m.gpa, io, wt, request.path)) return;
        const where = try moduleDir(arena, io, repo, module.name, display, m.options.refusal);
        const target: Target = .{ .request = request, .where = where, .display = display };
        if (request.from == .none) return m.populate(arena, io, target);
        return m.moveFrom(arena, io, target);
    }

    const Target = struct { request: worktree.SubmoduleMove, where: ModuleDir, display: []const u8 };

    /// A populated submodule, moved from its `HEAD` or a recorded commit.
    fn moveFrom(m: *Mover, arena: Allocator, io: Io, target: Target) MoveError!void {
        const request = target.request;
        const wt = m.repo.workDirectory().?;
        if (!request.force) {
            var sub = try openSubmodule(m.gpa, io, m.repo, request.path, m.options.open);
            defer sub.deinit(io);
            var index = try sub.openIndex(io);
            defer index.deinit();
            if (try three_way.indexDiffers(arena, io, sub.objectDatabase(), &index, try sub.headTree(io)) != null) {
                if (m.options.refusal) |r| r.set(target.display, "index");
                return error.DirtyIndex;
            }
        }
        if (!request.dry_run) {
            const dot_git = try arena.print("{s}/.git", .{request.path});
            const found = try fs.statAt(io, wt, dot_git);
            if (found != null and found.?.kind == .directory) {
                _ = try absorbGitDirs(m.gpa, io, m.repo, .{ .paths = &.{request.path}, .open = m.options.open, .refusal = m.options.refusal });
            }
            if (request.force) try connectGitDir(m.gpa, io, m.repo, request.path, try target.where.absolute(arena, io));
        }
        var sub = try openSubmodule(m.gpa, io, m.repo, request.path, m.options.open);
        defer sub.deinit(io);
        // A forced move reads nothing of where it comes from: it puts right
        // a submodule whose `HEAD` names a branch that is gone, too.
        const from: ?Oid = if (request.force) null else switch (request.from) {
            .head => (try headOf(m.gpa, io, &sub)) orelse return refuse(m.options.refusal, target.display, "HEAD", error.NoCurrentRevision),
            .commit => |commit| commit,
            .none => unreachable,
        };
        try m.checkoutToEnd(arena, io, &sub, from, target);
    }

    /// A submodule coming into being: its working tree connected to its
    /// repository in `modules`, an empty index, and its commit checked
    /// out, as git's `submodule_move_head` with no old head makes one.
    fn populate(m: *Mover, arena: Allocator, io: Io, target: Target) MoveError!void {
        const request = target.request;
        const wt = m.repo.workDirectory().?;
        var module_dir = disk_names.openDir(io, target.where.base.get(), target.where.path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return refuse(m.options.refusal, target.display, target.where.path, error.NotCloned),
            else => |e| return e,
        };
        defer module_dir.close(io);
        if (!try discover.directory.isGitDirectory(io, module_dir)) return refuse(m.options.refusal, target.display, target.where.path, error.NotCloned);
        if (request.dry_run) {
            var sub = try openModule(m.gpa, io, m.repo, module_dir, m.options.open);
            defer sub.deinit(io);
            const to = request.to orelse return;
            var hex: [hash.max_hex_len]u8 = undefined;
            if (!try sub.objectDatabase().exists(io, to)) return refuse(m.options.refusal, target.display, to.hex(&hex), error.CommitMissing);
            return;
        }
        try fs.makeDirs(io, wt, request.path, m.repo.sharedPermissions());
        var work = try disk_names.openDir(io, wt, request.path, .{});
        defer work.close(io);
        try connect(arena, io, m.repo, work, try fs.realPathAlloc(arena, io, work, "."), module_dir, try fs.realPathAlloc(arena, io, module_dir, "."));
        // git's `submodule_reset_index`: whatever index the repository
        // kept from an earlier checkout is not this one's.
        module_dir.deleteFile(io, "index") catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        var sub = try openSubmodule(m.gpa, io, m.repo, request.path, m.options.open);
        defer sub.deinit(io);
        try m.checkoutToEnd(arena, io, &sub, null, target);
    }

    /// `checkoutIn`, whatever refs of the submodule are not known to be
    /// durable: the superproject's command tells it once it is done.
    fn checkoutToEnd(m: *Mover, arena: Allocator, io: Io, sub: *Repository, from: ?Oid, target: Target) MoveError!void {
        return durability.settled(m.repo.refStore(), durability.toEnd(sub.refStore(), checkoutIn, .{ m, arena, io, sub, from, target }));
    }

    /// `read-tree --recurse-submodules` in the submodule, from `from` to
    /// the request's commit, then its `HEAD` detached there, or the
    /// submodule taken away.
    fn checkoutIn(m: *Mover, arena: Allocator, io: Io, sub: *Repository, from: ?Oid, target: Target) MoveError!void {
        const request = target.request;
        var hex: [hash.max_hex_len]u8 = undefined;
        const new_tree: Oid = if (request.to) |to|
            try commitTreeOf(sub, io, to) orelse return refuse(m.options.refusal, target.display, to.hex(&hex), error.CommitMissing)
        else
            sub.objectFormat().emptyTree();
        if (request.force and request.dry_run) return;

        var locked: ?Repository.LockedIndex = if (request.dry_run) null else try sub.lockIndex(io);
        defer if (locked) |*l| l.deinit(io);
        var plain: ?Index = if (request.dry_run) try sub.openIndex(io) else null;
        defer if (plain) |*p| p.deinit();
        const index: *Index = if (locked) |*l| &l.index else &plain.?;

        var nested: Mover = .{
            .gpa = m.gpa,
            .repo = sub,
            .index = index,
            .options = m.options,
            .prefix = try arena.print("{s}/", .{target.display}),
            .depth = m.depth + 1,
        };
        var filters = try loadFilters(arena, m.gpa, io, sub, m.options.filters);
        defer if (filters) |*f| f.deinit(io);
        const through: Through = if (filters) |*f| .{ .drivers = &f.drivers } else .none;
        if (request.force) {
            var state = try sub.loadWorktree(io, .{ .filters = through });
            defer state.deinit(io);
            var rules = state.rules();
            rules.submodules = nested.submodules();
            var left_out: three_way.LeftOut = try .read(m.gpa, io, sub);
            defer left_out.deinit();
            _ = try sparse_checkout.unmarkPresent(io, sub, index);
            _ = worktree.checkout(m.gpa, io, sub.workDirectory().?, .{ .index = index, .db = sub.objectDatabase(), .tree = new_tree, .mode = .force }, .{
                .rules = rules,
                .left_out = left_out.forCheckout(),
                .programs = m.options.programs,
            }) catch |err| return m.passOn(&nested, err);
        } else {
            const old_tree: ?Oid = if (from) |commit|
                try commitTreeOf(sub, io, commit) orelse return refuse(m.options.refusal, target.display, commit.hex(&hex), error.CommitMissing)
            else
                null;
            var outcome = three_way.fastForward(m.gpa, io, sub, .{ .index = index, .old = old_tree, .new = new_tree }, .{
                .submodules = nested.submodules(),
                .dry_run = request.dry_run,
                .grants = .{ .programs = m.options.programs, .hooks = null, .filters = through },
            }) catch |err| return m.passOn(&nested, err);
            outcome.deinit();
        }
        if (request.dry_run) return;
        try locked.?.commit(io);
        if (request.to) |to| return m.detach(io, sub, to);
        try m.takeAway(io, target);
    }

    /// A nested mover's refusal is this one's.
    fn passOn(m: *Mover, nested: *const Mover, err: MoveError) MoveError {
        if (err == error.SubmoduleNotUpdated) m.failure = nested.failure;
        return err;
    }

    /// `update-ref --no-deref HEAD <commit>` in the submodule.
    fn detach(m: *Mover, io: Io, sub: *Repository, to: Oid) MoveError!void {
        var runner = try lent_runner.ownRunner(io, sub, m.options.hooks);
        defer if (runner) |*r| r.deinit();
        var tx = sub.beginRefs(if (runner) |*r| r else null);
        defer tx.deinit(io);
        try tx.change("HEAD", .{ .direct = to }, .any, .{ .no_deref = true });
        const log: ?refs_mod.LogMessage = if (m.options.who) |who| .{ .who = who, .message = "", .policy = sub.reflogPolicy() } else null;
        tx.commit(io, log) catch |err| {
            try lent_runner.takeFailure(&runner, m.options.hooks);
            return err;
        };
        try lent_runner.takeOutput(&runner, m.options.hooks);
    }

    /// The submodule's `.git` file, its directory once empty, and its
    /// repository's `core.worktree`, gone.
    fn takeAway(m: *Mover, io: Io, target: Target) MoveError!void {
        const wt = m.repo.workDirectory().?;
        var work = try disk_names.openDir(io, wt, target.request.path, .{});
        defer work.close(io);
        work.deleteFile(io, ".git") catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        disk_names.deleteDir(io, wt, target.request.path) catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => {},
            else => |e| return e,
        };
        var module_dir = try disk_names.openDir(io, target.where.base.get(), target.where.path, .{});
        defer module_dir.close(io);
        try setCoreWorktree(io, m.repo, module_dir, null);
    }
};

/// The tree of `commit` in `repo`, or `null` when the repository does not
/// have it.
fn commitTreeOf(repo: *Repository, io: Io, commit: Oid) Error!?Oid {
    if (!try repo.objectDatabase().exists(io, commit)) return null;
    return try repo.commitTree(io, commit);
}

//=========================================================================
// git branch --recurse-submodules
//=========================================================================

/// The `.gitmodules` the tree `tree` carries at its top, as git reads it
/// for a revision (`gitmodules_config_oid`); none is an empty one.
pub fn gitmodulesOfTree(gpa: Allocator, io: Io, repo: *Repository, tree: Oid) Self.Error!Gitmodules {
    const db = repo.objectDatabase();
    const found = try db.read(io, tree);
    defer db.allocator().free(found.bytes);
    if (found.type != .tree) return error.UnexpectedObjectType;
    const parsed: object.Tree = .parse(repo.objectFormat(), found.bytes);
    const entry = (try parsed.find(".gitmodules")) orelse return .empty(gpa);
    const blob = try db.read(io, entry.oid);
    defer db.allocator().free(blob.bytes);
    if (blob.type != .blob) return .empty(gpa);
    return Gitmodules.parse(gpa, blob.bytes);
}

/// Whether a checkout, a reset or a `read-tree` moves the submodules:
/// `--recurse-submodules` or `--no-recurse-submodules` (`explicit`), else
/// `submodule.recurse`. One that does hands a `Mover` to the update.
pub fn updatesRecurse(config: *const config_mod.Config, explicit: ?bool) Self.Error!bool {
    return explicit orelse try config.getBool("submodule.recurse", false);
}

/// Whether `git branch` makes its branches in the submodules too:
/// `--recurse-submodules` (`explicit`) or `submodule.recurse`, and either
/// only under `submodule.propagateBranches`. `explicit` without it is
/// `error.BranchesNotPropagated`, which git dies on.
pub fn branchesRecurse(config: *const config_mod.Config, explicit: bool) Self.Error!bool {
    const propagate = try config.getBool("submodule.propagatebranches", false);
    if (explicit and !propagate) return error.BranchesNotPropagated;
    return (explicit or try config.getBool("submodule.recurse", false)) and propagate;
}

/// How `createBranches` makes its branches.
pub const BranchOptions = struct {
    /// Who each reflog line is by.
    who: object.Signature,
    /// The superproject's runner, told by `reference-transaction` of its
    /// branch; each submodule runs its own hooks of its, with the same
    /// permission and options. `null` runs none.
    hooks: ?*hooks_mod.Runner,
    /// `-f`.
    force: bool = false,
    /// As `commit.branch.Options.track`; `null` takes
    /// `branch.autoSetupMerge`, in each submodule its own.
    track: ?branch_mod.Track = null,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// git's `create_branches_recursively`, `git branch --recurse-submodules
/// <name> <start>`: the branch made in the superproject at `start`, and in
/// each active submodule the start's tree has, at the commit its gitlink
/// records, theirs in turn. Every one is checked before any is made: a
/// submodule whose repository is nowhere is `error.NotCloned`, one where
/// the branch cannot be made its reason. Each submodule's branch is set up
/// to track what the superproject's start is, as its own remotes map it.
pub fn createBranches(gpa: Allocator, io: Io, repo: *Repository, inputs: branch_mod.Inputs, options: BranchOptions) Self.Error!void {
    return durability.toEnd(repo.refStore(), createBranchesSteps, .{ gpa, io, repo, inputs, options });
}

fn createBranchesSteps(gpa: Allocator, io: Io, repo: *Repository, inputs: branch_mod.Inputs, options: BranchOptions) Self.Error!void {
    try branchesIn(gpa, io, repo, .{ .name = inputs.name, .start = inputs.start, .track = options.track }, options, true);
    try branchesIn(gpa, io, repo, .{ .name = inputs.name, .start = inputs.start, .track = options.track }, options, false);
}

/// One repository's part of `createBranches`: `tracking` the
/// superproject's branch point, `null` at the top, where it is the start's
/// own; `track` what the command line said, `null` the repository's
/// configuration.
const BranchesAt = struct {
    name: []const u8,
    start: []const u8,
    tracking: ?[]const u8 = null,
    track: ?branch_mod.Track,
    prefix: []const u8 = "",
    depth: u32 = 0,
};

fn branchesIn(gpa: Allocator, io: Io, repo: *Repository, at: BranchesAt, options: BranchOptions, dry_run: bool) Error!void {
    if (at.depth > max_depth) return refuse(options.refusal, at.prefix, "", error.NestingTooDeep);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const start = try branch_mod.resolveStart(arena, io, repo, .{
        .start = at.start,
        .clock = .{ .now = gitdate.timestamp(options.who.when_secs), .local_offset_minutes = options.who.offset_minutes },
    });
    const tracking = at.tracking orelse start.ref;
    const how = at.track orelse try branch_mod.configuredTrack(repo.configuration());
    // What `submodule_create_branch` passes on: `--no-track`,
    // `--track=direct`, `--track=inherit`, or nothing.
    const passed: ?branch_mod.Track = switch (how) {
        .never => .never,
        .always, .explicit => .explicit,
        .inherit => .inherit,
        .remote, .simple => null,
    };

    var subs: std.ArrayList(TreeSubmodule) = .empty;
    defer for (subs.items) |*s| if (s.repo) |*r| r.deinit(io);
    const root = try repo.commitTree(io, start.oid);
    var modules = try gitmodulesOfTree(gpa, io, repo, root);
    defer modules.deinit();
    try submodulesOfTree(arena, io, repo, &modules, .{ .oid = root }, options.open, &subs);
    for (subs.items) |s| {
        if (s.repo == null) return refuse(options.refusal, try join(arena, at.prefix, s.path), s.name, error.NotCloned);
    }
    var hex: [hash.max_hex_len]u8 = undefined;
    for (subs.items) |*s| {
        const inner: BranchesAt = .{
            .name = at.name,
            .start = try arena.dupe(u8, s.oid.hex(&hex)),
            .tracking = tracking,
            .track = passed,
            .prefix = try arena.print("{s}{s}/", .{ at.prefix, s.path }),
            .depth = at.depth + 1,
        };
        try branchesIn(gpa, io, &s.repo.?, inner, options, true);
    }
    var created = try branch_mod.create(gpa, io, repo, .{ .name = at.name, .start = at.start }, .{
        .who = options.who,
        .hooks = options.hooks,
        .force = options.force,
        .track = .never,
        .dry_run = dry_run,
    });
    created.deinit();
    if (dry_run) return;
    if (tracking) |orig| _ = try branch_mod.setTracking(arena, io, repo, .{ .name = at.name, .orig = orig, .how = how });
    for (subs.items) |*s| {
        const inner: BranchesAt = .{
            .name = at.name,
            .start = try arena.dupe(u8, s.oid.hex(&hex)),
            .tracking = tracking,
            .track = passed,
            .prefix = try arena.print("{s}{s}/", .{ at.prefix, s.path }),
            .depth = at.depth + 1,
        };
        var own = options;
        var runner = try lent_runner.ownRunner(io, &s.repo.?, options.hooks);
        defer if (runner) |*r| r.deinit();
        own.hooks = if (runner) |*r| r else null;
        const made = durability.toEnd(s.repo.?.refStore(), branchesIn, .{ gpa, io, &s.repo.?, inner, own, false });
        durability.settled(repo.refStore(), made) catch |err| {
            try lent_runner.takeFailure(&runner, options.hooks);
            return err;
        };
        try lent_runner.takeOutput(&runner, options.hooks);
    }
}

/// An active submodule a tree has: git's `submodule_tree_entry`.
const TreeSubmodule = struct { path: []const u8, name: []const u8, oid: Oid, repo: ?Repository };

/// git's `submodules_of_tree`: the active gitlinks under a tree, in tree
/// order, each with its repository, `null` where it is nowhere. git's goes
/// as deep as the trees do; this stops at `core.maxTreeDepth`, as every
/// walk of a tree here does.
fn submodulesOfTree(
    arena: Allocator,
    io: Io,
    repo: *Repository,
    modules: *const Gitmodules,
    tree: struct { oid: Oid, prefix: []const u8 = "", depth: u32 = 0 },
    open: ?Repository.OpenOptions,
    out: *std.ArrayList(TreeSubmodule),
) Error!void {
    const db = repo.objectDatabase();
    if (tree.depth > db.maxTreeDepth()) return error.TreeTooDeep;
    const found = try db.read(io, tree.oid);
    defer db.allocator().free(found.bytes);
    const parsed: object.Tree = .parse(repo.objectFormat(), found.bytes);
    var it = parsed.iterate();
    while (try it.next()) |entry| {
        const path = if (tree.prefix.len == 0) try arena.dupe(u8, entry.name) else try arena.print("{s}/{s}", .{ tree.prefix, entry.name });
        switch (entry.mode) {
            .gitlink => {
                const module = modules.byPath(path) orelse continue;
                if (!try isActive(arena, repo, module.name, path)) continue;
                const name = try arena.dupe(u8, module.name);
                try out.append(arena, .{ .path = path, .name = name, .oid = entry.oid, .repo = null });
                out.items[out.items.len - 1].repo = try openRepository(repo.allocator(), io, repo, .{ .path = path, .name = name }, open);
            },
            .tree => try submodulesOfTree(arena, io, repo, modules, .{ .oid = entry.oid, .prefix = path, .depth = tree.depth + 1 }, open, out),
            else => {},
        }
    }
}

//=========================================================================
// git submodule foreach
//=========================================================================

/// One populated submodule, as `Walk.next` hands it over.
pub const Visit = struct {
    /// From `.gitmodules`.
    name: []const u8,
    /// Relative to the top superproject's working tree.
    path: []const u8,
    /// Relative to the superproject that records it: git's `$sm_path`.
    local_path: []const u8,
    /// The commit its superproject's index records, or `null` while the
    /// gitlink is unmerged.
    recorded: ?Oid,
    /// 0 for the top superproject's own submodules.
    depth: u32,
    /// Its repository, open until the walk moves on.
    repo: *Repository,
};

/// How `walk` behaves.
pub const WalkOptions = struct {
    /// Which submodules of the top superproject; see `list`.
    paths: ?[]const []const u8 = null,
    /// `--recursive`: each submodule's own populated submodules follow it.
    recursive: bool = false,
    /// What each submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    refusal: ?*Refusal = null,
};

/// One repository a `Walk` is inside: its listing and how far through it,
/// the walk's own state.
pub const WalkFrame = struct {
    /// `null` for the top superproject, which the caller owns.
    repo_storage: ?Repository,
    repo: *Repository,
    listing: Listing,
    next: usize = 0,
    prefix: []const u8,
    depth: u32,
    arena: std.heap.ArenaAllocator,

    fn destroy(frame: *WalkFrame, gpa: Allocator, io: Io) void {
        frame.listing.deinit();
        if (frame.repo_storage) |*r| r.deinit(io);
        frame.arena.deinit();
        gpa.destroy(frame);
    }
};

/// Every populated submodule, one at a time, in the order `git submodule
/// foreach` visits them: a submodule, then — when recursive — its own,
/// depth first. Nothing is run; the caller does what it likes with each
/// repository.
pub const Walk = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    io: Io,
    options: WalkOptions,
    frames: std.ArrayList(*WalkFrame) = .empty,
    /// The last visit's repository, when it has no frame of its own.
    loose: ?*WalkFrame = null,

    /// The next populated submodule, or `null` when there are no more. The
    /// visit's slices and repository are valid until the next call.
    pub fn next(w: *Walk) Self.Error!?Visit {
        if (w.loose) |frame| {
            frame.destroy(w.gpa, w.io);
            w.loose = null;
        }
        while (w.frames.items.len > 0) {
            const frame = w.frames.items[w.frames.items.len - 1];
            // Each frame is one level below the one under it, and only the
            // caller's superproject, at the bottom, is not the walk's to close.
            aegis.assert.invariant(frame.depth == w.frames.items.len - 1, "each frame is one level below the one under it");
            aegis.assert.invariant((frame.repo_storage == null) == (frame.depth == 0), "only the superproject, at the bottom, is not the walk's to close");
            aegis.assert.invariant(frame.next <= frame.listing.entries.len, "a frame's next entry is within its listing");
            if (frame.next == frame.listing.entries.len) {
                _ = w.frames.pop();
                frame.destroy(w.gpa, w.io);
                continue;
            }
            const entry = frame.listing.entries[frame.next];
            frame.next += 1;
            const wt = frame.repo.workDirectory() orelse return error.BareRepository;
            var found = (try gitlink.open(w.gpa, w.io, wt, entry.path)) orelse continue;
            found.deinit(w.io);
            const display = try join(frame.arena.allocator(), frame.prefix, entry.path);
            const module = entry.module orelse return refuse(w.options.refusal, display, "", error.NoSubmoduleMapping);
            if (frame.depth + 1 > max_depth) return refuse(w.options.refusal, display, "", error.NestingTooDeep);

            const child = try w.gpa.create(WalkFrame);
            errdefer w.gpa.destroy(child);
            child.* = .{
                .repo_storage = try openSubmodule(w.gpa, w.io, frame.repo, entry.path, w.options.open),
                .repo = undefined,
                .listing = undefined,
                .prefix = undefined,
                .depth = frame.depth + 1,
                .arena = .init(w.gpa),
            };
            child.repo = &child.repo_storage.?;
            errdefer {
                child.repo_storage.?.deinit(w.io);
                child.arena.deinit();
            }
            child.prefix = try child.arena.allocator().print("{s}/", .{display});
            if (w.options.recursive) {
                try w.frames.ensureUnusedCapacity(w.gpa, 1);
                var index = try child.repo.openIndex(w.io);
                defer index.deinit();
                child.listing = try list(w.gpa, w.io, child.repo, &index, null);
                w.frames.appendAssumeCapacity(child);
            } else {
                child.listing = .{ .gpa = w.gpa, .arena = .{}, .entries = &.{}, .gitmodules = .empty(w.gpa) };
                w.loose = child;
            }
            return .{
                .name = module.name,
                .path = display,
                .local_path = entry.path,
                .recorded = entry.recorded,
                .depth = frame.depth,
                .repo = child.repo,
            };
        }
        return null;
    }

    /// Close every repository the walk opened.
    pub fn deinit(w: *Walk) void {
        if (w.loose) |frame| frame.destroy(w.gpa, w.io);
        while (w.frames.pop()) |frame| frame.destroy(w.gpa, w.io);
        w.frames.deinit(w.gpa);
        w.* = undefined;
    }
};

/// Begin walking `repo`'s populated submodules. `repo` is the caller's and
/// must outlive the walk.
pub fn walk(gpa: Allocator, io: Io, repo: *Repository, options: WalkOptions) Self.Error!Walk {
    var w: Walk = .{ .gpa = gpa, .io = io, .options = options };
    errdefer w.deinit();
    const top = try gpa.create(WalkFrame);
    errdefer gpa.destroy(top);
    var index = try repo.openIndex(io);
    defer index.deinit();
    top.* = .{
        .repo_storage = null,
        .repo = repo,
        .listing = try list(gpa, io, repo, &index, options.paths),
        .prefix = "",
        .depth = 0,
        .arena = .init(gpa),
    };
    w.frames.append(gpa, top) catch |err| {
        top.listing.deinit();
        top.arena.deinit();
        return err;
    };
    return w;
}

test "a path is empty or absent under a file where a directory was too, and not where a file or a link is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    try tmp.dir.createDirPath(io, "empty");
    try tmp.dir.createDirPath(io, "full/inner");
    for ([_][]const u8{ "missing", "missing/sub", "file/sub", "file/sub/deeper", "empty" }) |path|
        try std.testing.expect(try emptyOrAbsent(io, tmp.dir, path));
    for ([_][]const u8{ "file", "full" }) |path|
        try std.testing.expect(!try emptyOrAbsent(io, tmp.dir, path));
    if (@import("builtin").target.os.tag == .windows) return;
    try tmp.dir.symLink(io, "nowhere", "link", .{});
    try std.testing.expect(!try emptyOrAbsent(io, tmp.dir, "link"));
}
