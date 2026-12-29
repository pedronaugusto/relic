//! Partial clone: a repository that holds some of its objects and is
//! promised the rest.
//!
//! A clone with a filter — `blob:none`, `blob:limit=<size>`, `tree:<depth>`,
//! `object:type=<type>`, `sparse:oid=<blob>`, or several of them together
//! with `combine:` — asks the server to leave objects out of the pack, and
//! marks the
//! remote as the one that will give them later: `remote.<name>.promisor`
//! and `remote.<name>.partialclonefilter`, at repository format version 1.
//! Every pack from that remote is a promisor pack, with a `.promisor` file
//! beside it, and an object it names that the repository lacks is not
//! missing but promised. When something reads one — a checkout wants a
//! file's contents — the remote is asked for it, as git's lazy fetch asks:
//! the objects by name, `filter blob:none`, no negotiation, no tags. With
//! several promisor remotes each is asked in git's order until one gives
//! them (`promisorRemotes`).
//!
//! That fetch is a program's work for ssh and a credential helper's for
//! HTTP, so relic does it only when the caller installs a `Lazy` on the
//! repository, with the permission to run them. Without one a read of a
//! promised object is `error.ObjectNotFound`, as in any other repository.

const ErrorNamespace = @This();
const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const odb_mod = @import("../odb/odb.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const Means = @import("transport.zig").Means;
const config_mod = @import("../config/config.zig");
const credential = @import("../wire.zig").credential;
const auth = @import("../wire.zig").auth;
const transport = @import("transport.zig");
const repo_mod = @import("../repo/repo.zig");
const fsck = @import("../object/fsck.zig");
const promisors = @import("../wire.zig").promisors;
const warning = @import("../report.zig").warning;
const rev_index = @import("../odb/rev_index.zig");
const filter_spec = @import("../wire.zig").filter_spec;
const remote_mod = @import("../wire.zig").remote;
const url_mod = @import("../wire.zig").url;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from lazy object acquisition and partial-clone configuration.
pub const Error = error{NotAPartialClone} || transport.Error || remote_mod.Error || repo_mod.Error || Repository.WriteConfigError || odb_mod.Error || fsck.LoadError || Io.Dir.OpenError || Io.File.OpenError || Io.Writer.Error || std.mem.PrintError;

/// Errors from reading a filter.
pub const FilterError = filter_spec.Error;

/// The filter as git sends it, after reading it as git's
/// `list-objects-filter-options` reads it: `filter_spec.sendForm`. The
/// result is `arena`'s, or `spec` itself.
pub fn normalize(arena: Allocator, spec: []const u8) FilterError![]const u8 {
    return filter_spec.sendForm(arena, spec);
}

/// The remote a partial clone was promised its objects by: the first with
/// `remote.<name>.promisor` true, or the one `extensions.partialClone`
/// names, which is how git before 2.44 recorded it. `null` in a repository
/// that is not a partial clone. The name borrows `config`.
pub fn promisorRemote(config: *const config_mod.Config) ?[]const u8 {
    return promisors.first(config);
}

/// Every promisor remote, in the order git's lazy fetch asks them: each
/// remote with `remote.<name>.promisor` true or a
/// `remote.<name>.partialclonefilter`, as the configuration first names it,
/// and the one `extensions.partialClone` names last. The names borrow
/// `config`; the list is `arena`'s.
pub fn promisorRemotes(arena: Allocator, config: *const config_mod.Config) Allocator.Error![]const []const u8 {
    return promisors.remotes(arena, config);
}

/// Write into `repo`'s configuration what a server's `promisor-remote`
/// was answered with: the remotes `promisor.acceptFromServerUrl` has
/// configured (`remote.<name>.url` unless one was there, `promisor`,
/// `advertisedAs`), then what `promisor.storeFields` stores, saying each as
/// git says it.
pub fn storeAdvertised(io: Io, repo: *Repository, creates: []const promisors.Create, stores: []const promisors.Store, warnings: ?*warning.Warnings) Repository.WriteConfigError!void {
    if (creates.len == 0 and stores.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(repo.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var edits: std.ArrayList(Repository.ConfigEdit) = .empty;
    for (creates) |c| {
        if (!c.reuse) {
            try warning.note(warnings, .{ .promisor_auto_created = .{ .name = c.name, .url = try arena.print("{f}", .{url_mod.forMessage(c.url)}) } });
            try edits.append(arena, .{ .set = .{ .name = try arena.print("remote.{s}.url", .{c.name}), .value = c.url } });
        }
        try edits.append(arena, .{ .set = .{ .name = try arena.print("remote.{s}.promisor", .{c.name}), .value = "true" } });
        try edits.append(arena, .{ .set = .{ .name = try arena.print("remote.{s}.advertisedAs", .{c.name}), .value = c.advertised_as } });
    }
    for (stores) |store| try edits.append(arena, .{ .set = .{ .name = try store.key(arena), .value = store.new } });
    _ = try repo.writeConfig(io, .local, edits.items, .{});
    for (stores) |store| {
        try warning.note(warnings, .{ .promisor_stored = .{
            .field = switch (store.field) {
                .partial_clone_filter => "filter",
                .token => "token",
            },
            .remote = store.remote,
            .old = if (store.field == .token) "" else store.old,
            .new = if (store.field == .token) "" else store.new,
        } });
    }
}

/// Whether `name` is a promisor remote of `config`'s repository: one
/// `promisorRemotes` lists. A malformed `remote.<name>.promisor` is
/// refused, as git's `promisor_remote_config` dies on it.
pub fn isPromisor(config: *const config_mod.Config, name: []const u8) config_mod.ValueError!bool {
    var buf: [256]u8 = undefined;
    const key = std.mem.print(&buf, "remote.{s}.promisor", .{name}) catch return false;
    if (try config.getBool(key, false)) return true;
    const filter_key = std.mem.print(&buf, "remote.{s}.partialclonefilter", .{name}) catch return false;
    if (config.get(filter_key) != null) return true;
    const named = config.get("extensions.partialclone") orelse return false;
    return std.mem.eql(u8, named, name);
}

/// One line of a `.promisor` file: a ref the pack was fetched for.
pub const PromisorRef = struct {
    oid: Oid,
    name: []const u8,
};

/// Errors from `writePromisor`.
pub const WritePromisorError = odb_mod.Odb.WritePromisorError || Allocator.Error;

/// Mark the pack `name` in `db` as a promisor's: the refs it was fetched
/// for, `<oid> <name>` to a line, as git writes them; empty for a lazy
/// fetch, which fetches objects rather than refs.
pub fn writePromisor(gpa: Allocator, io: Io, db: *const odb_mod.Odb, name: Oid, refs: []const PromisorRef) WritePromisorError!void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (refs) |ref| try text.print(gpa, "{f} {s}\n", .{ ref.oid, ref.name });
    try db.writePromisor(io, name, text.items, .replace);
}

/// A partial clone's lazy fetch: what a read of a promised object asks
/// the promisor remote through. Install it on the repository with
/// `install`; it must outlive the installation.
pub const Lazy = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    repo: *Repository,
    options: Options,
    /// The error behind the last `error.PromisorFetchFailed`.
    failure: ?ErrorNamespace.Error = null,
    /// A refused credential, described.
    auth_failure: auth.Failure = .{},
    /// How many fetches it made, and for how many objects.
    fetches: u32 = 0,
    objects: u32 = 0,
    interface: odb_mod.Odb.Lazy = .{ .vtable = &.{ .fetch = fetchFn } },

    /// What the fetches are made with.
    pub const Options = struct {
        /// What the promisor remote is reached with (`transport.Means`).
        means: Means,
        prompt: ?credential.Prompt = null,
        /// Whether what arrives is checked as a fetch checks it: `null`
        /// takes `fetch.fsckObjects` or `transfer.fsckObjects`; see
        /// `fetch.Options.check_objects`.
        check_objects: ?bool = null,
        /// The promisor remotes a server's `promisor-remote` was answered
        /// with taking, which are asked first, as git asks them.
        accepted: []const []const u8 = &.{},
        /// Where what git would print as a warning goes, as values: see
        /// `warning.Warnings`.
        warnings: ?*warning.Warnings = null,
    };

    /// A lazy fetch for `repo`, a partial clone.
    pub fn init(gpa: Allocator, repo: *Repository, options: Options) Lazy {
        return .{ .gpa = gpa, .repo = repo, .options = options };
    }

    /// Stop asking, and release the failure's description.
    pub fn deinit(l: *Lazy) void {
        l.uninstall();
        l.auth_failure.deinit();
        l.* = undefined;
    }

    /// Have every read of a missing object in the repository ask.
    pub fn install(l: *Lazy) void {
        l.repo.objectDatabase().lazy = &l.interface;
    }

    /// Stop asking.
    pub fn uninstall(l: *Lazy) void {
        if (l.repo.objectDatabase().lazy) |lazy| {
            if (lazy == &l.interface) l.repo.objectDatabase().lazy = null;
        }
    }

    fn fetchFn(lazy: *odb_mod.Odb.Lazy, io: Io, oids: []const Oid) odb_mod.Odb.Lazy.FetchError!void {
        const l: *Lazy = @fieldParentPtr("interface", lazy);
        l.fetch(io, oids) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                l.failure = err;
                return error.PromisorFetchFailed;
            },
        };
    }

    /// Ask the promisor remotes for `oids`, all in one request to each, as
    /// git's lazy fetch asks them: in `promisorRemotes`' order, the next one
    /// asked only when a request fails, and then for what is still missing.
    /// The last failure is the one returned when none gives everything.
    pub fn fetch(l: *Lazy, io: Io, oids: []const Oid) ErrorNamespace.Error!void {
        if (oids.len == 0) return;
        const repo = l.repo;
        // Nothing the fetch itself reads may ask again.
        const saved = repo.objectDatabase().lazy;
        repo.objectDatabase().lazy = null;
        defer repo.objectDatabase().lazy = saved;
        var arena_state: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const borrowed = try promisorRemotes(arena, repo.configuration());
        const names = try arena.alloc([]const u8, borrowed.len);
        // fetchFrom may publish configuration while registering a filter.
        // Keep every remote name under the request's owner across that edit.
        // The remotes a server's advertisement was answered with taking
        // come first, each half in the configuration's order.
        var at: usize = 0;
        for ([_]bool{ true, false }) |taken| {
            for (borrowed) |name| {
                const is_taken = for (l.options.accepted) |a| {
                    if (std.mem.eql(u8, a, name)) break true;
                } else false;
                if (is_taken != taken) continue;
                names[at] = try arena.dupe(u8, name);
                at += 1;
            }
        }
        if (names.len == 0) return error.NotAPartialClone;
        var remaining = try arena.dupe(Oid, oids);
        var last_error: ErrorNamespace.Error = error.NotAPartialClone;
        for (names) |name| {
            if (l.fetchFrom(io, name, remaining)) |_| {
                l.fetches += 1;
                l.objects += @intCast(remaining.len);
                return;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => last_error = err,
            }
            // What came before the failure is not asked for again.
            try repo.objectDatabase().refresh(io);
            var kept: usize = 0;
            for (remaining) |oid| {
                if (!try repo.objectDatabase().exists(io, oid)) {
                    remaining[kept] = oid;
                    kept += 1;
                }
            }
            remaining = remaining[0..kept];
            if (remaining.len == 0) return;
        }
        return last_error;
    }

    /// One request to the promisor remote `name`. A promisor remote with no
    /// `partialclonefilter` is given `blob:none` first, in the repository's
    /// configuration, as git's lazy fetch registers it; a filter that another
    /// process gave it by then stays.
    fn fetchFrom(l: *Lazy, io: Io, name: []const u8, oids: []const Oid) ErrorNamespace.Error!void {
        const repo = l.repo;
        {
            var buf: [256]u8 = undefined;
            const key = try std.mem.print(&buf, "remote.{s}.partialclonefilter", .{name});
            while (repo.configuration().get(key) == null) {
                var write = repo.prepareConfig(io, .local, &.{.{ .set = .{ .name = key, .value = "blob:none" } }}, .{}) catch |err| switch (err) {
                    // Looked for again in what the other process wrote.
                    error.ConfigChanged => {
                        _ = try repo.refreshConfig(io, .{});
                        continue;
                    },
                    else => |e| return e,
                };
                defer write.deinit(io);
                _ = try write.commit(io);
            }
        }
        var remote = try remote_mod.Remote.get(l.gpa, repo.configuration(), repo.objectFormat(), name);
        defer remote.deinit();
        if (remote.urls.len == 0) return error.NotAPartialClone;
        var session = try transport.Session.open(l.gpa, io, remote.urls[0], .{ .service = .upload_pack, .kind = repo.objectFormat() }, .{
            .means = l.options.means,
            .config = repo.configuration(),
            .service_program = remote.upload_pack,
            .prompt = l.options.prompt,
            .auth_failure = &l.auth_failure,
            .remote_name = remote.name,
            .repository = repo,
        });
        defer session.deinit(io);
        var opened_pack_dir = try repo.objectDatabase().openPackDirectory(io);
        defer opened_pack_dir.deinit(io);
        const pack_dir = opened_pack_dir.borrow().*;
        var rules = try fsck.forTransfer(l.gpa, io, repo.configuration(), .{ .kind = repo.objectFormat(), .scope = .fetch, .base = .of(repo.topDirectory()) }, .{ .explicit = l.options.check_objects, .sink = null });
        defer if (rules) |*r| r.deinit(l.gpa);
        var fetched = try session.fetch(l.gpa, io, .{ .db = repo.objectDatabase(), .pack_dir = .of(pack_dir), .request = .{
            .wants = oids,
            .tips = &.{},
            .include_tag = false,
            .filter = "blob:none",
        } }, .{ .receive = .{ .keep = true, .fsck = if (rules) |*r| r else null, .promised = true, .reverse_index = try rev_index.wanted(repo.configuration()) } });
        defer fetched.deinit(io);
        if (fetched.pack) |pack_name| try writePromisor(l.gpa, io, repo.objectDatabase(), pack_name, &.{});
        for (fetched.uri_packs) |p| try writePromisor(l.gpa, io, repo.objectDatabase(), p.name, &.{});
        // The promisor files name the packs now: their `.keep`s give their entries back.
        try fetched.finish(io, l.options.warnings);
    }

    /// Fetch, in one request, every blob below `tree` that the repository
    /// lacks — what a checkout of `tree` will read — as git fetches them
    /// before it checks out rather than one at a time.
    pub fn prefetchTree(l: *Lazy, io: Io, tree: Oid) ErrorNamespace.Error!void {
        var missing: std.ArrayList(Oid) = .empty;
        defer missing.deinit(l.gpa);
        var seen: Oid.Set = .empty;
        defer seen.deinit(l.gpa);
        var stack: std.ArrayList(Oid) = .empty;
        defer stack.deinit(l.gpa);
        try stack.append(l.gpa, tree);
        const db = l.repo.objectDatabase();
        while (stack.pop()) |oid| {
            if ((try seen.getOrPut(l.gpa, oid)).found_existing) continue;
            if (!try db.exists(io, oid)) {
                // A tree the filter left out is fetched first; its blobs
                // are then looked at.
                try l.fetch(io, &.{oid});
                try db.refresh(io);
            }
            const found = try db.read(io, oid);
            defer db.allocator().free(found.bytes);
            var entries = object.Tree.parse(db.objectFormat(), found.bytes).iterate();
            while (try entries.next()) |entry| switch (entry.mode) {
                .tree => try stack.append(l.gpa, entry.oid),
                .gitlink => {},
                else => {
                    if ((try seen.getOrPut(l.gpa, entry.oid)).found_existing) continue;
                    if (!try db.exists(io, entry.oid)) try missing.append(l.gpa, entry.oid);
                },
            };
        }
        try l.fetch(io, missing.items);
        try db.refresh(io);
    }
};

test "filters are read and sent as git reads and sends them, and the ones git does not have are refused by name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("blob:none", try normalize(arena, "blob:none"));
    try std.testing.expectEqualStrings("blob:limit=1024", try normalize(arena, "blob:limit=1k"));
    try std.testing.expectEqualStrings("blob:limit=5", try normalize(arena, "blob:limit=5"));
    try std.testing.expectEqualStrings("tree:0", try normalize(arena, "tree:0"));
    try expect.failure(error.InvalidFilter, normalize(arena, "blob:some"));
    try expect.failure(error.InvalidFilter, normalize(arena, "tree:x"));
    try std.testing.expectEqualStrings("combine:blob:none+tree:3", try normalize(arena, "combine:blob:none+tree:3"));
    try std.testing.expectEqualStrings("combine:blob:limit=1k+tree:3", try normalize(arena, "combine:blob:limit=1k+tree:3"));
    try std.testing.expectEqualStrings("combine:blob:none+sparse:oid=main%3aspec", try normalize(arena, "combine:blob:none+sparse:oid=main%3aspec"));
    try std.testing.expectEqualStrings("object:type=tree", try normalize(arena, "object:type=tree"));
    try std.testing.expectEqualStrings("sparse:oid=main:spec", try normalize(arena, "sparse:oid=main:spec"));
    try expect.failure(error.InvalidFilter, normalize(arena, "object:type=file"));
    try std.testing.expectEqualStrings("combine:blob:none+", try normalize(arena, "combine:blob:none+"));
    try expect.failure(error.InvalidFilter, normalize(arena, "combine:"));
    try expect.failure(error.InvalidFilter, normalize(arena, "combine:blob:none+tree:x"));
    try expect.failure(error.InvalidFilter, normalize(arena, "combine:blob:none+sparse:oid=a~b"));
    try expect.failure(error.InvalidFilter, normalize(arena, "sparse:path=x"));
}

test "a malformed remote.<name>.promisor is refused, as git dies on it, where the remote was taken for no promisor" {
    var config = try config_mod.Config.parseText(std.testing.allocator, "[remote \"lop\"]\n\turl = https://example.com/lop\n\tpromisor = maybe\n", .local);
    defer config.deinit();
    try expect.failure(error.NotABoolean, isPromisor(&config, "lop"));
}

test "fuzz: a filter is sent as git spells it or refused by name" {
    try shakedown.check(std.testing.allocator, {}, fuzzFilter, .{});
}

fn fuzzFilter(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [128]u8 = undefined;
    const input = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(input);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    _ = normalize(arena_state.allocator(), input) catch |err| switch (err) {
        error.InvalidFilter => return,
        else => |e| return e,
    };
}
