//! git's `update-server-info` (`server-info.c`): the files a dumb HTTP
//! client reads to fetch without a git on the other side -- `info/refs`,
//! every ref with its peeled tag, and `objects/info/packs`, every pack of
//! the repository's own. `repack` writes them unless told not to, as
//! `receive-pack` does under `receive.updateServerInfo`.

const Self = @This();
const std = @import("std");
const seam = @import("input.zig");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const odb_mod = @import("../odb/odb.zig");
const repo_mod = @import("../repo/repo.zig");
const order = @import("../text.zig").order;
const Repository = repo_mod.Repository;

/// Failures of `updateServerInfo`.
pub const Error = repo_mod.Error || Io.File.OpenError || Io.Dir.CreateDirPathError || Io.Dir.RenameError || Io.Dir.DeleteFileError || aegis.own.ReadFileError || Io.Writer.Error;

/// git's `update_server_info` without `--force`: `info/refs` and
/// `objects/info/packs` written again when what they would hold differs
/// from what they hold, through a temporary renamed into place, and
/// `info/rev-cache`, which older gits left, removed.
pub fn updateServerInfo(gpa: Allocator, io: Io, repo: *Repository) Self.Error!void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const shared = repo.sharedPermissions();

    var refs: std.Io.Writer.Allocating = .init(arena);
    try infoRefs(gpa, io, repo, &refs.writer);
    try update(arena, io, repo.commonDirectory(), "info", "refs", refs.written(), shared);

    const db = repo.objectDatabase();
    var packs: std.Io.Writer.Allocating = .init(arena);
    try infoPacks(arena, io, db, &packs.writer);
    try update(arena, io, db.objectsDirectory(), "info", "packs", packs.written(), shared);

    repo.commonDirectory().deleteFile(io, "info/rev-cache") catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => |e| return e,
    };
}

/// `generate_info_refs`: every ref under `refs/` in name order, a symbolic
/// one by what it resolves to, as `<name>\t<ref>`, and below a tag what it
/// peels to as `<name>\t<ref>^{}` when that is there.
fn infoRefs(gpa: Allocator, io: Io, repo: *Repository, out: *Io.Writer) Self.Error!void {
    const store = repo.refStore();
    const db = repo.objectDatabase();
    var listed = try store.list(gpa, io, "refs/");
    defer listed.deinit();
    var hex: [hash.max_hex_len]u8 = undefined;
    for (listed.entries) |entry| {
        const oid = switch (entry.target) {
            .direct => |oid| oid,
            .symbolic => blk: {
                const resolved = (try store.resolveUnbroken(gpa, io, entry.name)) orelse continue;
                defer gpa.free(resolved.name);
                break :blk resolved.oid;
            },
        };
        try out.print("{s}\t{s}\n", .{ oid.hex(&hex), entry.name });
        // git's `deref_tag`: down every tag to what is not one; a target
        // that is not there writes no line.
        var current = oid;
        var peeled = false;
        while (true) {
            const header = db.readHeader(io, current) catch |err| switch (err) {
                error.ObjectNotFound => break,
                else => |e| return e,
            };
            if (header.type != .tag) {
                if (peeled) try out.print("{s}\t{s}^{{}}\n", .{ current.hex(&hex), entry.name });
                break;
            }
            const found = try db.read(io, current);
            defer db.allocator().free(found.bytes);
            var tag = try object.Tag.parse(gpa, repo.objectFormat(), found.bytes);
            defer tag.deinit();
            current = tag.target;
            peeled = true;
        }
    }
}

/// `write_pack_info_file`: `P <pack>` for every pack of the database's own
/// directory, then an empty line. The packs the file already lists keep
/// their places when it lists only packs that are there, as git's
/// `init_pack_info` keeps them; the others follow.
fn infoPacks(arena: Allocator, io: Io, db: *odb_mod.Odb, out: *Io.Writer) Self.Error!void {
    const pack_dir = db.objectsDirectory().openDir(io, "pack", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return out.writeAll("\n"),
        else => |e| return e,
    };
    defer pack_dir.close(io);
    var present: std.ArrayList([]const u8) = .empty;
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| {
        // Every local pack, as `repo_for_each_pack` gives them, whatever it is
        // named: `maintenance`'s loose-objects task writes `loose-<name>`.
        if (!std.mem.endsWith(u8, entry.name, ".idx")) continue;
        var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        const pack_name = disk_names.beside(&name_buf, entry.name[0 .. entry.name.len - 4], ".pack") orelse continue;
        disk_names.access(io, pack_dir, pack_name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        try present.append(arena, try arena.dupe(u8, pack_name));
    }
    order.bytes([]const u8, present.items);

    var ordered: std.ArrayList([]const u8) = .empty;
    const old: []const u8 = seam.file(io, db.objectsDirectory(), "info/packs", arena, .pack_list) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => "",
        else => |e| return e,
    };
    var lines = std.mem.splitScalar(u8, old, '\n');
    var stale = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "P ")) {
            const name = line[2..];
            for (present.items) |p| {
                if (std.mem.eql(u8, p, name)) break;
            } else {
                stale = true;
                break;
            }
            for (ordered.items) |o| {
                if (std.mem.eql(u8, o, name)) break;
            } else try ordered.append(arena, name);
        } else if (line[0] == 'D' or line[0] == 'T') {
            stale = true;
            break;
        }
    }
    if (stale) ordered.clearRetainingCapacity();
    for (present.items) |p| {
        for (ordered.items) |o| {
            if (std.mem.eql(u8, o, p)) break;
        } else try ordered.append(arena, p);
    }
    for (ordered.items) |name| try out.print("P {s}\n", .{name});
    try out.writeAll("\n");
}

/// `update_info_file`: `<sub_dir>/<name>` in `dir` holds `bytes`, written
/// to a temporary beside it and renamed over it only when it held
/// something else.
fn update(arena: Allocator, io: Io, dir: Io.Dir, sub_dir: []const u8, name: []const u8, bytes: []const u8, shared: fs.Shared) Self.Error!void {
    var path_buf: [64]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ sub_dir, name }) catch aegis.assert.never("both names are this file's own, a few bytes each");
    if (seam.file(io, dir, path, arena, .{ .compared = bytes.len })) |old| {
        if (std.mem.eql(u8, old, bytes)) return;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir, error.StreamTooLong => {},
        else => |e| return e,
    }
    try fs.makeDirs(io, dir, sub_dir, shared);
    var temp_buf: [96]u8 = undefined;
    var prefix_buf: [64]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "{s}/{s}_", .{ sub_dir, name }) catch aegis.assert.never("both names are this file's own, a few bytes each");
    const temp = fs.tempName(io, &temp_buf, prefix);
    {
        const file = try dir.createFile(io, temp, .{ .exclusive = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        fs.writeAllFlushed(&writer, bytes) catch |err| {
            // The write's error is the one to report; a temporary left behind holds nothing anyone reads.
            fs.removeLeftover(io, dir, temp);
            return err;
        };
    }
    try fs.adjustShared(io, dir, temp, shared);
    fs.rename(io, dir, temp, path) catch |err| {
        // The rename's error is the one to report; a temporary left behind holds nothing anyone reads.
        fs.removeLeftover(io, dir, temp);
        return err;
    };
}

test "a cancel that lands in asking whether a pack is there is returned, not taken for a pack left out of info/packs" {
    const testgit = @import("../testing/git.zig");
    const testing_io = @import("../testing/io.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "one", "two" }) |message| {
        try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
        try git.exec(io, &.{ "repack", "-q" });
    }
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const Update = struct {
        repo: *Repository,
        pub fn run(u: *@This(), fio: Io) !void {
            try updateServerInfo(gpa, fio, u.repo);
        }
    };
    var info: Update = .{ .repo = &repo };
    try testing_io.eachCallCanceled(gpa, io, &info, .dirAccess);
}
