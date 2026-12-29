//! A remote on this machine: a path, or a `file://` URL.
//!
//! git reaches a repository on the same machine by starting
//! `git-upload-pack` there and talking to it over a pipe. relic has the
//! repository's own reader and needs no second program: the other
//! repository is opened in process, its refs are read as they are, and the
//! objects a fetch needs are found with `object_walk.missing` and written
//! straight into this repository's `objects/pack` as one pack, from the
//! other's object database. Nothing is spawned, and nothing goes through a
//! wire format that both ends of the same process would only have to parse.

const ErrorNamespace = @This();
const std = @import("std");
const disk_names = @import("../fs.zig").disk_names;
const builtin = @import("builtin");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config_mod = @import("../config/config.zig");
const hash = @import("../hash/hash.zig");
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("../repo/repo.zig");
const odb_mod = @import("../odb/odb.zig");
const pack = @import("../odb/pack.zig");
const protocol = @import("../wire.zig").protocol;
const object_walk = @import("../walk/object/walk.zig");
const url_mod = @import("../wire.zig").url;
const object = @import("../object/object.zig");
const hidden_refs = @import("../wire.zig").hidden;

const Oid = hash.Oid;

/// Errors from a repository on this machine used as a remote.
pub const Error = errors: {
    break :errors error{
        /// The path names no repository.
        NotARepository,
        /// The repository has hooks a push would run — `pre-receive`, `update`,
        /// `post-receive` and the rest — and the caller gave no permission to
        /// run programs (`receive_pack.Options.programs`).
        RemoteHooksNotRun,
    } || repo_mod.Error || repo_mod.Repository.WriteShallowError || object_walk.Error || refs_mod.ReadError || refs_mod.TransactionError;
};

/// What the other repository is opened with on behalf of one configured by
/// `config`: the person's system and global files, which git's
/// `upload-pack` and `receive-pack` read there for themselves -- who may
/// use the repository (`safe.directory`), what it refuses (`receive.*`,
/// `transfer.*`), its hooks and its filters. The values given for one
/// command are left out, as git takes them out of the environment of the
/// program it starts on another repository.
pub fn personsOptions(config: ?*const config_mod.Config) repo_mod.Repository.OpenOptions {
    var sources: config_mod.Sources = if (config) |c| c.sources else .{};
    sources.command = &.{};
    sources.pairs = &.{};
    return .{ .user_config = sources };
}

/// Another repository, open.
pub const Remote = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    repo: repo_mod.Repository,
    /// The refs not shown: `uploadpack.hideRefs` and `transfer.hideRefs`
    /// from the repository's configuration, or `receive.hideRefs` once
    /// `serve` says a push is coming.
    hidden: hidden_refs.Refs,

    /// Open the repository at `location`: a path, relative to the current
    /// directory or absolute, or a `file://` URL. The path is the
    /// repository — its working tree, its `.git`, or a bare repository —
    /// or, where there is none, the repository of that name with `.git`
    /// after it, as git's `enter_repo` finds one. Nothing above it is
    /// searched, as git does not search above a remote's.
    pub fn open(gpa: Allocator, io: Io, location: []const u8, options: repo_mod.Repository.OpenOptions) ErrorNamespace.Error!Remote {
        var identity = url_mod.Identity.parse(gpa, location) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotARepository,
        };
        defer identity.deinit();
        const parsed = identity.url;
        if (!parsed.isLocalRepository()) return error.NotARepository;
        var opened = openAt(gpa, io, parsed.path, options) catch |err| switch (err) {
            error.NotARepository => named: {
                const base = std.mem.trimEnd(u8, parsed.path, if (builtin.target.os.tag == .windows) "/\\" else "/");
                if (base.len == 0) return error.NotARepository;
                const with_suffix = try gpa.print("{s}.git", .{base});
                defer gpa.free(with_suffix);
                break :named try openAt(gpa, io, with_suffix, options);
            },
            else => |e| return e,
        };
        errdefer opened.deinit(io);
        const hidden = try hidden_refs.Refs.load(gpa, opened.configuration(), .upload_pack);
        return .{ .gpa = gpa, .repo = opened, .hidden = hidden };
    }

    fn openAt(gpa: Allocator, io: Io, path: []const u8, options: repo_mod.Repository.OpenOptions) ErrorNamespace.Error!repo_mod.Repository {
        var dir = disk_names.openDir(io, .cwd(), path, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.NotARepository,
        };
        defer dir.close(io);
        var open_options = options;
        open_options.discover = false;
        // Its objects and refs are there to be read whatever has become of
        // its working tree.
        open_options.core_worktree = .optional;
        return repo_mod.Repository.open(gpa, io, dir, open_options);
    }

    /// Close the repository.
    pub fn deinit(r: *Remote, io: Io) void {
        r.hidden.deinit();
        r.repo.deinit(io);
        r.* = undefined;
    }

    /// Hide what the repository hides from `service`: a push is shown
    /// what `receive.hideRefs` leaves.
    pub fn serve(r: *Remote, service: hidden_refs.Service) ErrorNamespace.Error!void {
        const hidden = try hidden_refs.Refs.load(r.gpa, r.repo.configuration(), service);
        r.hidden.deinit();
        r.hidden = hidden;
    }

    /// Whether `name` is a ref the repository does not show.
    pub fn isHidden(r: *const Remote, name: []const u8) bool {
        return r.hidden.isHidden(name, name);
    }

    /// The refs the other repository shows, as a server lists them: `HEAD`
    /// first, with its target, then every ref under `refs/` in name order,
    /// each annotated tag with what it peels to. A hidden ref is left out.
    pub fn listRefs(r: *Remote, gpa: Allocator, io: Io, prefixes: []const []const u8) ErrorNamespace.Error!protocol.RefList {
        return r.listWith(gpa, io, prefixes, false);
    }

    /// `listRefs`, the hidden refs included: what a server asks of itself
    /// when it decides whether a want is a ref's tip.
    pub fn listAllRefs(r: *Remote, gpa: Allocator, io: Io, prefixes: []const []const u8) ErrorNamespace.Error!protocol.RefList {
        return r.listWith(gpa, io, prefixes, true);
    }

    fn listWith(r: *Remote, gpa: Allocator, io: Io, prefixes: []const []const u8, include_hidden: bool) ErrorNamespace.Error!protocol.RefList {
        var list: protocol.RefList = .{ .arena = .init(gpa), .refs = &.{} };
        errdefer list.arena.deinit();
        const arena = list.arena.allocator();
        var out: std.ArrayList(protocol.RemoteRef) = .empty;
        const kind = r.repo.objectFormat();

        if (matches("HEAD", prefixes) and (include_hidden or !r.isHidden("HEAD"))) {
            if (try r.repo.refStore().read(gpa, io, "HEAD")) |head| switch (head) {
                .symbolic => |target| broken: {
                    defer gpa.free(target);
                    // A `HEAD` that goes round in a circle is broken, and
                    // left out as git leaves a broken ref out.
                    const resolved = r.repo.refStore().resolve(gpa, io, "HEAD") catch |err| switch (err) {
                        error.SymbolicRefLoop => break :broken,
                        else => |e| return e,
                    };
                    if (resolved) |res| {
                        defer gpa.free(res.name);
                        try out.append(arena, .{
                            .name = "HEAD",
                            .oid = res.oid,
                            .symref_target = try arena.dupe(u8, target),
                        });
                    } else {
                        try out.append(arena, .{
                            .name = "HEAD",
                            .oid = .zero(kind),
                            .symref_target = try arena.dupe(u8, target),
                            .unborn = true,
                        });
                    }
                },
                .direct => |oid| try out.append(arena, .{ .name = "HEAD", .oid = oid }),
            };
        }

        var listing = try r.repo.refStore().list(gpa, io, "refs/");
        defer listing.deinit();
        for (listing.entries) |entry| {
            if (!matches(entry.name, prefixes)) continue;
            if (!include_hidden and r.isHidden(entry.name)) continue;
            var ref: protocol.RemoteRef = .{ .name = try arena.dupe(u8, entry.name), .oid = .zero(kind) };
            switch (entry.target) {
                .direct => |oid| ref.oid = oid,
                .symbolic => |target| {
                    // A dangling or circular one is left out, as git
                    // leaves a broken ref out.
                    const resolved = (r.repo.refStore().resolve(gpa, io, entry.name) catch |err| switch (err) {
                        error.SymbolicRefLoop => continue,
                        else => |e| return e,
                    }) orelse continue;
                    defer gpa.free(resolved.name);
                    ref.oid = resolved.oid;
                    ref.symref_target = try arena.dupe(u8, target);
                },
            }
            if (entry.peeled) |peeled| {
                ref.peeled = peeled;
            } else if (try r.repo.objectDatabase().exists(io, ref.oid)) {
                const header = try r.repo.objectDatabase().readHeader(io, ref.oid);
                if (header.type == .tag) ref.peeled = try r.peeledTo(io, ref.oid);
            }
            try out.append(arena, ref);
        }
        list.refs = try out.toOwnedSlice(arena);
        return list;
    }

    /// What the tag `oid` peels to by the types the tags name, as git's
    /// `peel_object` has it: the object at the end need not be here. `null`
    /// where a tag on the way is missing or malformed.
    fn peeledTo(r: *Remote, io: Io, oid: Oid) ErrorNamespace.Error!?Oid {
        const db = r.repo.objectDatabase();
        var current = oid;
        while (true) {
            const found = db.read(io, current) catch |err| switch (err) {
                error.ObjectNotFound => return null,
                else => |e| return e,
            };
            defer db.allocator().free(found.bytes);
            var tag = object.Tag.parse(r.gpa, r.repo.objectFormat(), found.bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            defer tag.deinit();
            if (tag.target_type != .tag) return tag.target;
            current = tag.target;
        }
    }

    pub const CopyOptions = struct { pack_dir: aegis.own.Unowned(Io.Dir), haves: []const Oid = &.{}, include_tags: bool = false, pack: ?odb_mod.PackOptions = null };

    /// Put in `into` — whose `objects/pack` is `pack_dir` — every object
    /// reachable from `wants` that is not reachable from `haves`, as one
    /// pack written from this repository's objects. With `include_tags`,
    /// every annotated tag that points at something in the pack comes too,
    /// as a server's `include-tag` sends it. `null` when there is nothing to
    /// copy. `into` is refreshed to read the new pack.
    /// `pack` `null` takes the source repository's settings, as the upload-pack
    /// git runs there builds the pack.
    pub fn copyObjects(
        r: *Remote,
        io: Io,
        into: *odb_mod.Odb,
        wants: []const Oid,
        with: CopyOptions,
    ) ErrorNamespace.Error!?pack.WriteReport {
        // git's upload-pack and pack-objects run with replace refs off.
        const followed = r.repo.objectDatabase().pauseReplacements();
        defer r.repo.objectDatabase().resumeReplacements(followed);
        const pack_dir = with.pack_dir.get();
        const haves = with.haves;
        const include_tags = with.include_tags;
        var options = with.pack orelse r.repo.objectDatabase().packOptions();
        options.into = into;
        var collected = try object_walk.missing(r.gpa, io, r.repo.objectDatabase(), wants, .{ .exclude = haves });
        defer collected.deinit();
        if (collected.entries.len == 0) return null;

        if (include_tags) {
            var sending: Oid.Set = .empty;
            defer sending.deinit(r.gpa);
            for (collected.entries) |entry| try sending.put(r.gpa, entry.oid, {});
            var extra: std.ArrayList(odb_mod.PackEntry) = .empty;
            defer extra.deinit(r.gpa);
            var tags = try r.repo.refStore().list(r.gpa, io, "refs/tags/");
            defer tags.deinit();
            for (tags.entries) |entry| {
                const start = switch (entry.target) {
                    .direct => |oid| oid,
                    .symbolic => continue,
                };
                // A chain of tags: every tag object on it, if it ends at
                // something being sent.
                var chain: std.ArrayList(Oid) = .empty;
                defer chain.deinit(r.gpa);
                var current = start;
                var depth: u8 = 0;
                while (depth < 16) : (depth += 1) {
                    if (!try r.repo.objectDatabase().exists(io, current)) break;
                    const header = try r.repo.objectDatabase().readHeader(io, current);
                    if (header.type != .tag) break;
                    try chain.append(r.gpa, current);
                    const found = try r.repo.objectDatabase().read(io, current);
                    defer r.repo.objectDatabase().allocator().free(found.bytes);
                    var tag = try object.Tag.parse(r.gpa, r.repo.objectFormat(), found.bytes);
                    defer tag.deinit();
                    current = tag.target;
                }
                if (chain.items.len == 0 or !sending.contains(current)) continue;
                for (chain.items) |tag_oid| {
                    if (sending.contains(tag_oid) or try into.exists(io, tag_oid)) continue;
                    try sending.put(r.gpa, tag_oid, {});
                    try extra.append(r.gpa, .{ .oid = tag_oid });
                }
            }
            if (extra.items.len != 0) {
                const arena = collected.arena.allocator();
                collected.entries = try std.mem.concat(arena, odb_mod.PackEntry, &.{ collected.entries, extra.items });
            }
        }

        var report = try r.repo.objectDatabase().writePack(io, pack_dir, collected.entries, options);
        errdefer if (report.keep) |*token| token.deinit(io);
        try into.refresh(io);
        return report;
    }
};

fn matches(name: []const u8, prefixes: []const []const u8) bool {
    if (prefixes.len == 0) return true;
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

test "a repository is found by its name without .git, and one of the bare name comes first, as git's enter_repo looks" {
    const testing = std.testing;
    const testremote = @import("../testing/remote.zig");
    const expect = @import("shakedown").expect;
    const http_backend = @import("http_backend.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testremote.historyRepo(gpa, io, 2);
    defer source.deinit();
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    const bare = try gpa.print("{s}/p.git", .{root_path});
    defer gpa.free(bare);
    const plain = try gpa.print("{s}/p", .{root_path});
    defer gpa.free(plain);
    const url = try gpa.print("file://{s}{s}", .{ if (builtin.target.os.tag == .windows) "/" else "", plain });
    defer gpa.free(url);
    const slashed = try gpa.print("{s}/", .{plain});
    defer gpa.free(slashed);
    try source.exec(io, &.{ "clone", "-q", "--bare", ".", bare });
    const tip = try source.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(tip);
    // A directory of the name that is no repository is passed over.
    for ([_]bool{ false, true }) |there| {
        if (there) try root.dir.createDirPath(io, "p");
        for ([_][]const u8{ plain, url, slashed }) |location| {
            try source.exec(io, &.{ "ls-remote", "--exit-code", location, "refs/heads/main" });
            var found = try Remote.open(gpa, io, location, .{});
            defer found.deinit(io);
            try testing.expect(found.repo.isBare());
        }
    }
    var served = (try http_backend.openServed(gpa, io, root_path, "p", true)).?;
    served.deinit(io);
    try testing.expect(try http_backend.openServed(gpa, io, root_path, "other", true) == null);
    // At the longest path Windows is given, a byte past it, and at what one
    // request over HTTP/2 can hold: not found on every system.
    for ([_]usize{ disk_names.max_path, disk_names.max_path + 1, 64 << 10 }) |length| {
        const asked = try gpa.alloc(u8, length - root_path.len - 1);
        defer gpa.free(asked);
        for (asked, 0..) |*c, i| c.* = if (i % 2 == 0 or i + 1 == asked.len) 'a' else '/';
        try testing.expect(try http_backend.openServed(gpa, io, root_path, asked, true) == null);
    }
    try expect.failure(error.NotARepository, Remote.open(gpa, io, root_path, .{}));

    // The name itself, once it is a repository.
    try source.exec(io, &.{ "init", "-q", plain });
    source.report_failures = false;
    try expect.failure(error.GitFailed, source.exec(io, &.{ "ls-remote", "--exit-code", plain, "refs/heads/main" }));
    var first = try Remote.open(gpa, io, plain, .{});
    defer first.deinit(io);
    try testing.expect(!first.repo.isBare());
}
