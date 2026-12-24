//! What the security suite builds its hostile inputs with: a repository
//! made by the machine's git, its object database open to relic, and trees
//! written byte for byte, so that a name no well-behaved git writes can
//! still reach relic the way a crafted history delivers it.

const std = @import("std");
const path_mod = @import("../../names.zig").path;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("../git.zig");
const hash = @import("../../hash/hash.zig");
const odb_mod = @import("../../odb/odb.zig");
const index_mod = @import("../../index/index.zig");
const worktree = @import("../../checkout/checkout.zig");
const ignore = @import("../../patterns.zig").ignore;
const attributes = @import("../../patterns.zig").attributes;
const submodule = @import("../../submodule/submodule.zig");

const Oid = hash.Oid;

/// A repository and the stores a checkout writes through.
pub const Harness = struct {
    repo: testgit.Repo,
    git_dir: Io.Dir,
    db: odb_mod.Odb,
    index: index_mod.Index,
    rules: ignore.Stack,
    attrs: attributes.Attrs,

    pub fn init(gpa: Allocator, io: Io) !Harness {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        errdefer repo.deinit();
        const git_dir = try repo.gitDir(io);
        var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
        errdefer db.deinit(io);
        return .{
            .repo = repo,
            .git_dir = git_dir,
            .db = db,
            .index = index_mod.Index.initEmpty(gpa, .sha1),
            .rules = ignore.init(gpa, .{}),
            .attrs = try attributes.Attrs.init(gpa, .{ .case_fold = false }),
        };
    }

    pub fn deinit(h: *Harness, io: Io) void {
        h.attrs.deinit();
        h.rules.deinit();
        h.index.deinit();
        h.db.deinit(io);
        h.git_dir.close(io);
        h.repo.deinit();
        h.* = undefined;
    }

    /// The rules git's own tests check out hostile trees with:
    /// `core.protectHFS` and `core.protectNTFS` both on, on every platform.
    pub fn worktreeRules(h: *Harness) worktree.Rules {
        var rules: worktree.Rules = .folder(&h.rules, &h.attrs, .{ .without = &.{} });
        rules.protect = .{ .ntfs = true, .hfs = true };
        return rules;
    }

    /// Check `root` out into the working tree, and say which rule refused
    /// it, or `null` when it was written.
    pub fn checkout(h: *Harness, gpa: Allocator, io: Io, root: Oid) !?path_mod.Reason {
        var refusal: worktree.Refusal = .{};
        _ = worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = root, .mode = .replace_staged }, .{
            .rules = h.worktreeRules(),
            .refusal = &refusal,
            .programs = null,
        }) catch |err| switch (err) {
            error.UnsafePath => return refusal.reason orelse error.TestUnexpectedResult,
            else => return err,
        };
        return null;
    }

    pub fn blob(h: *Harness, io: Io, bytes: []const u8) !Oid {
        return h.db.write(io, .blob, bytes);
    }

    pub fn writeTree(h: *Harness, gpa: Allocator, io: Io, entries: []const Entry) !Oid {
        return rawTree(gpa, io, &h.db, entries);
    }
};

/// One tree entry as it is stored: the mode's text, the name, the object.
pub const Entry = struct { mode: []const u8, name: []const u8, oid: Oid };

/// A tree with exactly these entries, in this order, whatever their names.
pub fn rawTree(gpa: Allocator, io: Io, db: *odb_mod.Odb, entries: []const Entry) !Oid {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    for (entries) |e| {
        try bytes.print(gpa, "{s} {s}\x00", .{ e.mode, e.name });
        try bytes.appendSlice(gpa, e.oid.raw());
    }
    return db.write(io, .tree, bytes.items);
}

/// The bytes of a tree with these entries, for a check that reads them.
pub fn treeBytes(gpa: Allocator, entries: []const Entry) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    for (entries) |e| {
        try bytes.print(gpa, "{s} {s}\x00", .{ e.mode, e.name });
        try bytes.appendSlice(gpa, e.oid.raw());
    }
    return bytes.toOwnedSlice(gpa);
}

/// A submodule transport that clones with the machine's git, as the
/// suite's submodule tests do.
pub const GitClone = struct {
    git: *testgit.Repo,
    clones: u32 = 0,
    interface: submodule.Transport = .{ .vtable = &.{ .clone = clone, .fetch = fetch } },

    pub fn seam(t: *GitClone) *submodule.Transport {
        return &t.interface;
    }

    fn clone(transport: *submodule.Transport, gpa: std.mem.Allocator, io: Io, request: submodule.CloneRequest) submodule.TransportError!void {
        const t: *GitClone = @fieldParentPtr("interface", transport);
        const target = request.git_dir.get().realPathFileAlloc(io, ".", gpa) catch return error.TransportFailed;
        defer gpa.free(target);
        t.git.exec(io, &.{ "clone", "-q", "--bare", request.url, target }) catch return error.TransportFailed;
        t.git.exec(io, &.{ "--git-dir", target, "config", "core.bare", "false" }) catch return error.TransportFailed;
        t.clones += 1;
    }

    fn fetch(_: *submodule.Transport, _: std.mem.Allocator, _: Io, _: submodule.FetchRequest) submodule.TransportError!void {
        return error.TransportFailed;
    }
};
