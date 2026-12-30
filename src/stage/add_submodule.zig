//! git's `submodule add` (`builtin/submodule--helper.c`): a repository
//! cloned into the working tree, or one already there, made a submodule: its
//! commit in the index, its section in `.gitmodules`, staged with it, and
//! its url in the superproject's configuration.

const ErrorNamespace = @This();
const Self = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const object = @import("../object/object.zig");
const index_mod = @import("../index/index.zig");
const FoldedNames = @import("../index/folded_names.zig").FoldedNames;
const repo_mod = @import("../repo/repo.zig");
const durability = @import("../refs/durability.zig");
const checkout = @import("../checkout/checkout.zig");
const Grants = @import("../repo/grants.zig").Grants;
const hooks_mod = @import("../hooks.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const glob = @import("../text.zig").glob;
const attributes = @import("../patterns.zig").attributes;
const ignore = @import("../patterns.zig").ignore;
const sparse_index = @import("../index/sparse_index.zig");
const pathspec_mod = @import("../patterns.zig").pathspec;
const top_path = @import("../patterns/top_path.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const Cone = @import("cone.zig").Cone;
const gitlink = @import("../discover.zig").gitlink;
const gitmodules = @import("../config/gitmodules.zig");
const checkKey = @import("../config/config.zig").checkKey;
const ref_names = @import("../names.zig").ref;
const url_mod = @import("../wire.zig").url;
const submodule = @import("../submodule/submodule.zig");
const Repository = repo_mod.Repository;
const Index = index_mod.Index;

/// How `add` makes the submodule.
pub const Options = struct {
    /// Where it goes, from the top of the working tree; `null` is the name
    /// in its url, as `git clone` takes it. Under `core.ignoreCase` each
    /// name in it is spelled as the index has it, or else as the disk does,
    /// and `Added.path` says how. Under `core.precomposeUnicode` it is
    /// taken as it is given, as a path of `worktree.addAll` is: a caller
    /// composes it.
    path: ?[]const u8 = null,
    /// `--name`: what it is called; `null` is its path.
    name: ?[]const u8 = null,
    /// `-b`: the branch checked out in what is cloned, and the one
    /// `submodule.update` with `remote` brings it to.
    branch: ?[]const u8 = null,
    /// `-f`: an ignored path is no refusal, nor one whose submodule the
    /// index still has; a repository `modules/<name>` already holds is
    /// taken as it is, one that an add which failed left at the path with no
    /// file checked out among them; and a name used for another path has a number put
    /// after it.
    force: bool = false,
    /// Who the lines in the submodule's logs are by.
    who: object.Signature,
    /// What the superproject's files are read and `.gitmodules` staged
    /// through, and the permission to run the submodule's own filters and
    /// hooks. No hook of the superproject runs here.
    grants: Grants,
    /// The filters the submodule's files are written through.
    submodule_filters: submodule.FilterSource = .configured,
    /// The submodule's own hooks, as `submodule.UpdateOptions.hooks`. A
    /// failed `post-checkout` is `error.HookRejected`, and the submodule is
    /// cloned and not added, as with git. Where the submodule is not at the
    /// path already they need `grants.programs`, and are
    /// `error.ProgramsNotGranted` before anything is cloned. `null` runs none.
    submodule_hooks: ?hooks_mod.Options,
    /// Filled in when a hook fails the add.
    hook_failure: ?*hooks_mod.Failure = null,
    /// What clones it. Its options say how deep, with what reference format
    /// and borrowing from what. Without one only a repository that is there
    /// already can be added, and any other is `error.NotCloned`.
    transport: ?*submodule.Transport = null,
    /// What the submodule's repository is opened with; `null` is the
    /// superproject's own `user_config`.
    open: ?Repository.OpenOptions = null,
    /// Where a refusal says which path, and which name or setting decided.
    refusal: ?*submodule.Refusal = null,
};

/// How a submodule's repository was come by.
pub const How = enum {
    /// It was cloned.
    cloned,
    /// It was in `modules/<name>`, taken with `Options.force`: git's
    /// "Reactivating local git directory".
    reactivated,
    /// It was at the path: git's "Adding existing repo". It stays as it is,
    /// a `.git` directory in the working tree too; `absorbGitDirs` moves
    /// one.
    existing,
};

/// What `add` added. Release it with `deinit`.
pub const Added = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    path: []const u8,
    name: []const u8,
    /// The url in the superproject's configuration: the one given, or a
    /// relative one resolved.
    url: []const u8,
    /// The commit the index now has for it.
    oid: Oid,
    how: How,

    pub fn deinit(a: *Added) void {
        a.arena.deinit();
        a.* = undefined;
    }
};

/// Failures of `add`.
pub const Error = submodule.Error || Repository.LockIndexError || Repository.WriteIndexError || sparse_index.Error || sparse_checkout.UnmarkPresentError || Cone.LoadError || ignore.Error || error{
    /// `.gitmodules` is in the index or in `HEAD` and not in the working
    /// tree: git's "please make sure that the .gitmodules file is in the
    /// working tree".
    GitmodulesMissing,
    /// No path was given, and the url names none: git's "No directory name
    /// could be guessed."
    NoDirectoryName,
    /// The url is no path from `./` or `../`, no absolute one and holds no
    /// `:`: git's "repo URL: '<url>' must be absolute or begin with
    /// ./|../".
    UrlNotAbsolute,
    /// The index has the path, or something under it: git's "already exists
    /// in the index"; with `Options.force`, something that is no submodule.
    /// The refusal's setting is what it has.
    PathInIndex,
    /// Something is at the path, or where a directory above it goes, that is
    /// no repository: git's "already exists and is not a valid git repo".
    PathOccupied,
    /// An ignore rule names the path, and `Options.force` is not set.
    PathIgnored,
    /// The path is outside the sparse checkout, where git's `add` stages
    /// nothing: it clones the submodule first and then fails.
    OutsideSparseCheckout,
    /// `.gitmodules` has the name for another path. The refusal's setting
    /// is that path.
    NameTaken,
    /// The name is empty or has a `..` in it: git's "is not a valid
    /// submodule name".
    InvalidSubmoduleName,
};

fn refuse(options: Options, path: []const u8, setting: []const u8, err: Self.Error) Self.Error {
    if (options.refusal) |r| r.set(path, setting);
    return err;
}

/// `git submodule add`: the repository at `url` made a submodule of `repo`,
/// cloned unless it is at the path already.
///
/// Everything that can be refused is, before anything is cloned: only what
/// the clone has can say that it lacks the branch, or that its objects are
/// named with another hash than the superproject's
/// (`error.ObjectFormatMismatch`). What fails after that leaves the
/// repository and its working tree, as git leaves them. What the index cannot
/// hold is refused before a setting is written, and the index is written
/// last, so it has the submodule and `.gitmodules` or neither; a second add
/// ends one that failed in between. Where no file was checked out yet, a
/// second add is `error.GitDirExists`, and one with `Options.force` checks
/// them out. git adds the empty working tree. With any file there and still
/// no index it is `error.DirectoryNotEmpty`, with `Options.force` too, as
/// that file may be someone's own: move the path away, and an add with
/// `Options.force` makes it anew.
///
/// A path that begins with `-` is `error.UnsafePath`: no command git gives
/// it to takes it for one, nor does `.gitmodules`. So is one inside another
/// submodule, or inside a repository the index has nothing of: git clones
/// there and stages nothing.
pub fn add(gpa: Allocator, io: Io, repo: *Repository, url: []const u8, options: Options) Self.Error!Added {
    return durability.toEnd(repo.refStore(), addSteps, .{ gpa, io, repo, url, options });
}

fn addSteps(gpa: Allocator, io: Io, repo: *Repository, url: []const u8, options: Options) Self.Error!Added {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const given = options.path orelse try url_mod.directoryName(arena, url);
    const asked = std.mem.trimEnd(u8, try top_path.normalize(arena, given), "/");
    if (!gitmodules.isRelativeUrl(url) and !std.Io.Dir.path.isAbsolute(url) and std.mem.findScalar(u8, url, ':') == null) return refuse(options, asked, url, error.UrlNotAbsolute);
    if (std.mem.startsWith(u8, asked, "-")) return refuse(options, asked, asked, error.UnsafePath);
    if (options.branch) |branch| {
        const ref = try arena.print("refs/heads/{s}", .{branch});
        _ = ref_names.checked(ref, .ref) catch return refuse(options, asked, branch, error.InvalidRefName);
    }
    const reached = try submodule.Placing.reachedAt(arena, io, repo, .{ .path = asked, .url = url }, options.refusal);

    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var rules = state.rules();
    const path, const name = named: {
        var index = try repo.openIndex(io);
        defer index.deinit();
        try sparse_index.expand(gpa, io, &index, repo.objectDatabase(), null);
        try refuseGitmodules(io, repo, wt, &index, options);
        const path = if (rules.ignore_case) try spelled(arena, gpa, io, wt, &index, asked, rules.precompose_unicode) else asked;
        try refuseInIndex(&index, path, options);
        try refuseInRepository(gpa, io, wt, &index, path, options);
        try refuseOutside(gpa, io, repo, path, options);
        if (!options.force) if (rules.ignore) |stack| try refuseIgnored(io, rules.over(&index, repo.objectDatabase()).from(wt), stack, path, options);
        break :named .{ path, try nameFor(arena, gpa, io, repo, &index, path, options) };
    };
    // The settings are named after it, and written once the clone is made.
    _ = checkKey(try arena.print("submodule.{s}.path", .{name})) catch |err| return refuse(options, path, name, err);
    const placing: submodule.Placing = .{
        .path = path,
        .name = name,
        .url = reached,
        .branch = options.branch,
        .reuse = options.force,
        .who = options.who,
    };
    const there = try isThere(gpa, io, wt, path, options) and !left: {
        const clone = try placing.unfinished(arena, gpa, io, repo) orelse break :left false;
        if (clone.beside) |file| return refuse(options, path, file, error.DirectoryNotEmpty);
        if (!options.force) return refuse(options, path, clone.git_dir, error.GitDirExists);
        break :left true;
    };
    if (there) {
        _ = try commitAt(gpa, io, repo, wt, path, options);
    } else if (options.submodule_hooks != null and options.grants.programs == null) return error.ProgramsNotGranted;
    try placing.nameGitDir(gpa, io, repo);
    const how: How = if (there) .existing else switch (try placing.place(gpa, io, repo, .{
        .who = options.who,
        .transport = options.transport,
        .programs = options.grants.programs,
        .filters = options.submodule_filters,
        .hooks = options.submodule_hooks,
        .hook_failure = options.hook_failure,
        .open = options.open,
        .refusal = options.refusal,
    })) {
        .cloned => .cloned,
        .reactivated => .reactivated,
    };

    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const index = &locked.index;
    _ = try sparse_checkout.unmarkPresent(io, repo, index);
    try sparse_index.expand(gpa, io, index, repo.objectDatabase(), null);
    // Again: the clone took its time, and the index was not locked for it.
    try refuseGitmodules(io, repo, wt, index, options);
    try refuseInIndex(index, path, options);
    const oid = try stageCommit(gpa, io, repo, wt, rules, index, path, options);
    try register(arena, io, repo, wt, .{ .path = path, .name = name, .url = url, .reached = reached, .branch = options.branch });

    // Staged whether or not a rule ignores it or the sparse patterns leave
    // it out: both were asked of the path.
    rules.ignore = null;
    var paths = try pathspec_mod.parse(gpa, &.{".gitmodules"});
    defer paths.deinit();
    _ = try checkout.addAll(gpa, io, wt, .{ .index = index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = options.grants.programs, .paths = &paths, .sparse = true, .stage_deletions = false });
    try locked.commit(io);
    return .{ .arena = arena_instance, .path = path, .name = name, .url = reached, .oid = oid, .how = how };
}

/// git's `is_writing_gitmodules_ok`, and that the index has the file in no
/// conflict: git finds that out when the submodule is cloned already.
fn refuseGitmodules(io: Io, repo: *Repository, wt: Io.Dir, index: *const Index, options: Options) Self.Error!void {
    for (1..4) |stage| {
        if (index.findStage(".gitmodules", @intCast(stage)) != null) return refuse(options, ".gitmodules", "", error.GitmodulesUnmerged);
    }
    if (try fs.statAt(io, wt, ".gitmodules") != null) return;
    if (index.find(".gitmodules") != null) return refuse(options, ".gitmodules", "", error.GitmodulesMissing);
    const tree = try repo.headTree(io) orelse return;
    const db = repo.objectDatabase();
    const found = try db.read(io, tree);
    defer db.allocator().free(found.bytes);
    const parsed: object.Tree = .parse(repo.objectFormat(), found.bytes);
    if (try parsed.find(".gitmodules") != null) return refuse(options, ".gitmodules", "", error.GitmodulesMissing);
}

/// `path` in the spelling the superproject has for it on a disk that takes
/// names which differ in case for one: each name in it as the index has it,
/// and where the index has none, as the disk does. The result is `arena`'s.
fn spelled(arena: Allocator, gpa: Allocator, io: Io, wt: Io.Dir, index: *const Index, path: []const u8, precompose: bool) Self.Error![]const u8 {
    var names: FoldedNames = .init(gpa, index, true);
    defer names.deinit();
    const own = try arena.dupe(u8, path);
    var from: usize = 0;
    while (from < own.len) {
        const end = std.mem.findScalarPos(u8, own, from, '/') orelse own.len;
        const name = try names.find(own[0..end]);
        if (name.directory orelse name.entry) |there| {
            @memcpy(own[from..end], there[from..end]);
        } else {
            if (try fs.statAt(io, wt, own[0..end]) == null) break;
            try spellAsListed(io, wt, if (from == 0) "." else own[0 .. from - 1], own[from..end], precompose);
        }
        from = end + 1;
    }
    return own;
}

/// `name` made the name the directory `above` lists it by, where that is
/// `name` in another case: a disk that tells the two apart lists `name`.
fn spellAsListed(io: Io, wt: Io.Dir, above: []const u8, name: []u8, precompose: bool) Self.Error!void {
    var dir = try disk_names.openDir(io, wt, above, .{ .iterate = true });
    defer dir.close(io);
    var it: fs.Names = .init(dir, precompose);
    var buffer: [fs.name_max]u8 = undefined;
    var listed: ?[]const u8 = null;
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return;
        if (!std.ascii.eqlIgnoreCase(entry.name, name) or name.len > buffer.len) continue;
        @memcpy(buffer[0..name.len], entry.name);
        listed = buffer[0..name.len];
    }
    if (listed) |found| @memcpy(name, found);
}

/// git's `die_on_index_match`, and what its `add` refuses afterwards: a path
/// in another submodule.
fn refuseInIndex(index: *const Index, path: []const u8, options: Options) Self.Error!void {
    for (index.items()) |entry| {
        if (!std.mem.startsWith(u8, entry.path, path)) {
            const above = entry.mode == .gitlink and std.mem.startsWith(u8, path, entry.path) and path[entry.path.len] == '/';
            if (above) return refuse(options, path, entry.path, error.UnsafePath);
            continue;
        }
        if (entry.path.len == path.len) {
            if (options.force and entry.mode == .gitlink) continue;
        } else if (entry.path[path.len] != '/') continue;
        return refuse(options, path, entry.path, error.PathInIndex);
    }
}

/// Refuse a path inside a repository of the working tree, which no walk of
/// the superproject enters. A directory the index has files under is the
/// superproject's own, whatever it holds.
fn refuseInRepository(gpa: Allocator, io: Io, wt: Io.Dir, index: *const Index, path: []const u8, options: Options) Self.Error!void {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        const above = path[0..slash];
        if (index.hasDirectory(above)) continue;
        if (try gitlink.isRepository(gpa, io, wt, above)) return refuse(options, path, above, error.UnsafePath);
    }
}

fn refuseOutside(gpa: Allocator, io: Io, repo: *Repository, path: []const u8, options: Options) Self.Error!void {
    var cone: Cone = try .load(gpa, io, repo);
    defer cone.deinit();
    const directory = try gpa.print("{s}/", .{path});
    defer gpa.free(directory);
    if (!cone.includes(directory, false)) return refuse(options, path, "", error.OutsideSparseCheckout);
}

/// What git's `add` says of an ignored path, asked of the directory the
/// submodule is or will be.
fn refuseIgnored(io: Io, from: attributes.From, stack: *ignore.Stack, path: []const u8, options: Options) Self.Error!void {
    const mark = stack.mark();
    var checker: ignore.Checker = .init(stack.*, from);
    defer {
        stack.* = checker.toStack();
        stack.popTo(mark);
    }
    const found = try checker.match(io, path, .dir);
    if (found.excluded) return refuse(options, path, if (found.by) |by| by.source else "", error.PathIgnored);
}

/// The commit the repository at `path` has checked out, one the
/// superproject's index can hold.
fn commitAt(gpa: Allocator, io: Io, repo: *Repository, wt: Io.Dir, path: []const u8, options: Options) Self.Error!Oid {
    const commit = try gitlink.head(gpa, io, wt, path) orelse return refuse(options, path, "HEAD", error.NoCommitCheckedOut);
    if (commit.kind != repo.objectFormat()) return refuse(options, path, @tagName(commit.kind), error.ObjectFormatMismatch);
    return commit;
}

/// The commit checked out at `path` put into `index`, in the place of a file
/// the index has where a directory above it is, and of the path's conflict.
fn stageCommit(gpa: Allocator, io: Io, repo: *Repository, wt: Io.Dir, rules: checkout.Rules, index: *Index, path: []const u8, options: Options) Self.Error!Oid {
    const commit = try commitAt(gpa, io, repo, wt, path, options);
    const found = try fs.statAt(io, wt, path) orelse return refuse(options, path, "HEAD", error.NoCommitCheckedOut);
    var entry: index_mod.Entry = .{ .path = path, .oid = commit, .mode = .gitlink };
    rules.fillStat(&entry, found.stat);
    try index.takeRoom(path);
    try index.add(entry);
    _ = try index.resolveStages(path);
    return commit;
}

/// Whether a repository is at `path`, where nothing else may be.
fn isThere(gpa: Allocator, io: Io, wt: Io.Dir, path: []const u8, options: Options) Self.Error!bool {
    if (try checkout.notDirectoryAbove(io, wt, path)) |above| return refuse(options, path, above, error.PathOccupied);
    if (try fs.statAt(io, wt, path) == null) return false;
    if (!try gitlink.isRepository(gpa, io, wt, path)) return refuse(options, path, path, error.PathOccupied);
    return true;
}

/// The name the submodule at `path` is given: `options.name` or its path,
/// where `.gitmodules` has it for no other path; with `options.force` the
/// first `<name><n>` that is free.
fn nameFor(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, index: *const Index, path: []const u8, options: Options) Self.Error![]const u8 {
    var modules = try submodule.loadGitmodules(gpa, io, repo, index);
    defer modules.deinit();
    var name = try arena.dupe(u8, options.name orelse path);
    if (modules.byName(name)) |taken| if (taken.path) |other| if (!std.mem.eql(u8, other, path)) {
        if (!options.force) return refuse(options, path, other, error.NameTaken);
        var n: u32 = 1;
        const wanted = name;
        while (modules.byName(name) != null) : (n += 1) name = try arena.print("{s}{d}", .{ wanted, n });
    };
    if (!gitmodules.checkName(name)) return refuse(options, path, name, error.InvalidSubmoduleName);
    return name;
}

/// What the superproject's settings say of a submodule.
const Registered = struct {
    path: []const u8,
    name: []const u8,
    /// As it was given, for `.gitmodules`.
    url: []const u8,
    /// Resolved, for the superproject's configuration.
    reached: []const u8,
    branch: ?[]const u8,
};

/// git's `configure_added_submodule`, without what it stages.
fn register(arena: Allocator, io: Io, repo: *Repository, wt: Io.Dir, added: Registered) Self.Error!void {
    var shared: std.ArrayList(Repository.ConfigEdit) = .empty;
    try shared.append(arena, .{ .set = .{ .name = try arena.print("submodule.{s}.path", .{added.name}), .value = added.path } });
    try shared.append(arena, .{ .set = .{ .name = try arena.print("submodule.{s}.url", .{added.name}), .value = added.url } });
    if (added.branch) |branch| try shared.append(arena, .{ .set = .{ .name = try arena.print("submodule.{s}.branch", .{added.name}), .value = branch } });
    _ = try repo.writeConfigFile(io, wt, ".gitmodules", shared.items);

    var own: std.ArrayList(Repository.ConfigEdit) = .empty;
    try own.append(arena, .{ .set = .{ .name = try arena.print("submodule.{s}.url", .{added.name}), .value = added.reached } });
    if (!try isNamedActive(arena, repo, added.path)) try own.append(arena, .{ .set = .{ .name = try arena.print("submodule.{s}.active", .{added.name}), .value = "true" } });
    _ = try repo.writeConfig(io, .local, own.items, .{});
}

/// Whether a pattern of `submodule.active` names `path`, each read here as a
/// glob, not as the pathspec `isActive` reads it as.
fn isNamedActive(arena: Allocator, repo: *Repository, path: []const u8) Self.Error!bool {
    const patterns = try repo.configuration().all("submodule.active");
    defer repo.configuration().gpa.free(patterns);
    for (patterns) |pattern| {
        if (try glob.matches(arena, pattern, path, .{ .pathname = false })) return true;
    }
    return false;
}
