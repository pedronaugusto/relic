//! A repository's LFS locks as a server keeps them: in
//! `<git dir>/lfs/locks.json`, a JSON array as git-lfs writes its cache,
//! replaced under git's lock file. The HTTP locking API (`../server.zig`) and
//! git-lfs's pure-ssh protocol (`server/transfer.zig`) keep them here alike.
//! This is package plumbing, reached by no public name.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const fs = core.fs.engine;
const locks = @import("../locks.zig");
const go_text = @import("../go_text.zig");

/// Errors from reading and replacing the locks.
pub const Error = error{
    /// The file is not a list of locks: one another writer left cut short
    /// is refused rather than read as none.
    LfsStoreFailed,
    UnwritableTime,
} || Allocator.Error || Io.Cancelable || fs.LockFile.OpenError || fs.CommitError ||
    Io.Dir.CreateDirPathError || aegis.own.ReadFileError || Io.File.Writer.Error;

const dir_name = "lfs";
const name = "lfs/locks.json";

/// The locks as they are now, in `arena`.
pub fn read(arena: Allocator, io: Io, git_dir: Io.Dir) Error![]const locks.Lock {
    const bytes = (try fs.readFileAlloc(arena, io, git_dir, name, 64 << 20)) orelse return &.{};
    const page = locks.parseListPage(arena, .init(bytes)) catch return error.LfsStoreFailed;
    return page.locks;
}

/// The locks, held under git's lock file until `save` or `deinit`.
pub const Table = struct {
    io: Io,
    file: fs.LockFile,
    buffer: [4096]u8,
    list: []const locks.Lock,

    /// Take the locks of the repository at `git_dir`, read into `arena`,
    /// what is made for them given the permissions `shared` asks, so that
    /// everyone who shares the repository can take one. The table is
    /// `arena`'s, and its file `gpa`'s until `deinit`.
    pub fn take(gpa: Allocator, arena: Allocator, io: Io, git_dir: Io.Dir, shared: fs.Shared) Error!*Table {
        const t = try arena.create(Table);
        try fs.makeDirs(io, git_dir, dir_name, shared);
        t.* = .{ .io = io, .file = undefined, .buffer = undefined, .list = &.{} };
        t.file = try fs.LockFile.open(gpa, io, git_dir, .{ .sub_path = name, .buffer = &t.buffer }, .{
            .on_contention = .{ .wait = aegis.units.Duration(.second, u32).fromRaw(10).toIoDuration() },
            .sync = .per_file,
            .shared = shared,
        });
        errdefer t.file.deinit(io);
        t.list = try read(arena, io, git_dir);
        return t;
    }

    /// Replace the locks with `list`.
    pub fn save(t: *Table, list: []const locks.Lock) Error!void {
        locks.writeLockList(t.file.writer(), list) catch |err| switch (err) {
            error.WriteFailed => return t.file.file_writer.err orelse error.WriteFailed,
            error.UnwritableTime => return error.UnwritableTime,
        };
        try t.file.commit(t.io);
    }

    pub fn deinit(t: *Table) void {
        t.file.deinit(t.io);
    }
};

/// Whether the lock `l` is `who`'s own, by the name it was taken in. One
/// taken by no one in particular belongs to whoever is no one in particular:
/// where nobody is told apart, each may give back what any took.
pub fn isOwn(l: locks.Lock, who: ?[]const u8) bool {
    const owner = l.owner orelse return who == null;
    return go_text.same(owner, who orelse return false);
}

/// The page of `list`, in the order of the locks' ids, that starts at the
/// id `cursor` (the first lock without one), `limit` long, and the id the
/// next starts at. A cursor is a place in that order rather than a lock:
/// one whose lock was given back since goes on at the lock after it, so a
/// listing holds every lock that was there throughout. The locks are in
/// `arena`.
pub fn paged(arena: Allocator, list: []const locks.Lock, cursor: ?[]const u8, limit: usize) Allocator.Error!Page {
    const all = try arena.dupe(locks.Lock, list);
    std.mem.sortUnstable(locks.Lock, all, {}, lessId);
    var from: usize = 0;
    if (cursor) |id| {
        while (from < all.len and std.mem.order(u8, all[from].id, id) == .lt) from += 1;
    }
    const end = from + @min(limit, all.len - from);
    return .{ .locks = all[from..end], .next = if (end < all.len) all[end].id else null };
}

fn lessId(_: void, a: locks.Lock, b: locks.Lock) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

pub const Page = struct { locks: []const locks.Lock, next: ?[]const u8 };
