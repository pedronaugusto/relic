//! Objects held apart until they are accepted: git's `tmp_objdir`.
//!
//! A push's pack is received into a directory of its own under `objects`,
//! `tmp_objdir-incoming-<random>`, which no reader of the repository looks
//! in. A database opened on it reads its own objects first and then the
//! repository's (`Odb.borrow`), so a thin pack's bases are found and the
//! push can be checked whole — connected, its hooks run with the
//! quarantine as their object directory (`environment`). Accepted, its
//! files are moved into the repository's own `objects` (`migrate`), packs
//! with their index last so no reader meets an index whose pack is not
//! there; refused, the directory is removed (`discard`) and nothing of the
//! push is left behind.
//!
//! `git log --remerge-diff` holds the objects of each merge it makes again
//! in one too, `tmp_objdir-remerge-diff-<random>`, and discards them.

const ErrorNamespace = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const odb_mod = @import("odb.zig");
const keep = @import("keep.zig");
const pack = @import("pack.zig");
const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const sorting = @import("../sorting.zig");
const c_quote = @import("../text.zig").c_quote;

const Odb = odb_mod.Odb;

/// Errors from a quarantine.
pub const Error = odb_mod.Error || keep.Error || Io.Dir.RealPathError || Io.Dir.RenameError || Io.Dir.CreateDirError || Io.Dir.OpenError || Io.Dir.DeleteTreeError;

/// Objects received apart from `main`.
pub const Quarantine = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// Reads the quarantine, then the repository; writes the quarantine.
    db: Odb,
    /// The repository's `objects`, borrowed.
    objects: aegis.own.Unowned(Io.Dir),
    /// The quarantine directory's name under `objects`.
    name_buf: [64]u8,
    name_len: usize,
    /// Absolute paths: the quarantine, and the repository's `objects`.
    path: []u8,
    objects_path: []u8,
    /// The repository's permissions, for the directories made in it.
    shared: fs.Shared,
    /// Whether the directory is still there.
    open: bool = true,

    /// What the objects are held for, which names the directory.
    pub const Purpose = enum {
        /// A push's pack, until the push is accepted.
        incoming,
        /// The objects of a merge made again for its diff.
        remerge_diff,

        fn prefix(p: Purpose) []const u8 {
            return switch (p) {
                .incoming => "tmp_objdir-incoming-",
                .remerge_diff => "tmp_objdir-remerge-diff-",
            };
        }
    };

    /// Make the directory beside `main`'s objects and open a database on it.
    pub fn begin(gpa: Allocator, io: Io, main: *Odb, purpose: Purpose) ErrorNamespace.Error!Quarantine {
        const objects = main.objectsDirectory();
        var q: Quarantine = .{ .gpa = gpa, .db = undefined, .objects = .of(objects), .name_buf = undefined, .name_len = 0, .path = &.{}, .objects_path = &.{}, .shared = main.sharedPermissions() };
        const dir_name = fs.tempName(io, &q.name_buf, purpose.prefix());
        q.name_len = dir_name.len;
        try objects.createDir(io, dir_name, .default_dir);
        // Nothing in a quarantine never opened was accepted.
        errdefer fs.removeLeftoverTree(io, objects, dir_name);
        var dir = try objects.openDir(io, dir_name, .{ .iterate = true });
        defer dir.close(io);
        var settings = main.settings();
        // Thrown away with their directory, and so synced by nobody: git's
        // `close_loose_object` passes over a database it `will_destroy`.
        if (purpose == .remerge_diff) settings.fsync = .off;
        q.db = try Odb.openAt(gpa, io, dir, main.objectFormat(), settings);
        errdefer q.db.deinit(io);
        try q.db.borrow(io, objects);
        // Its history ends where the repository's does.
        q.db.shallow = try main.shallow.clone(gpa);
        // `/`-separated, as git's `tmp_objdir` names them to the hooks.
        const real = try fs.realPathAlloc(gpa, io, objects, ".");
        defer gpa.free(real);
        q.objects_path = try gpa.dupe(u8, real);
        errdefer gpa.free(q.objects_path);
        q.path = try std.mem.concat(gpa, u8, &.{ q.objects_path, "/", dir_name });
        return q;
    }

    /// The quarantine directory's name under `objects`.
    pub fn name(q: *const Quarantine) []const u8 {
        return q.name_buf[0..q.name_len];
    }

    /// What a program reading the push sees as its objects, as git's
    /// `tmp_objdir_env`: `GIT_OBJECT_DIRECTORY` and `GIT_QUARANTINE_PATH`
    /// the quarantine, `GIT_ALTERNATE_OBJECT_DIRECTORIES` the repository's
    /// own after any `inherited`, which is as the variable held it. The
    /// values live in `arena`.
    pub fn environment(q: *const Quarantine, arena: Allocator, inherited: ?[]const u8) Allocator.Error![3]Var {
        const own = try listed(arena, q.objects_path);
        const alternates = if (inherited) |before|
            try std.mem.concat(arena, u8, &.{ before, &.{Io.Dir.path.delimiter}, own })
        else
            own;
        return .{
            .{ .name = "GIT_ALTERNATE_OBJECT_DIRECTORIES", .value = alternates },
            .{ .name = "GIT_OBJECT_DIRECTORY", .value = q.path },
            .{ .name = "GIT_QUARANTINE_PATH", .value = q.path },
        };
    }

    /// `path` as `GIT_ALTERNATE_OBJECT_DIRECTORIES` lists it: in quotes
    /// where the delimiter in it would end it, or a quote it begins with
    /// would be read as one of these.
    fn listed(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        if (!std.mem.startsWith(u8, path, "\"") and std.mem.findScalar(u8, path, Io.Dir.path.delimiter) == null) return path;
        var out: Io.Writer.Allocating = .init(arena);
        out.writer.writeByte('"') catch return error.OutOfMemory;
        c_quote.writeBody(&out.writer, path, true) catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// One variable of `environment`.
    pub const Var = struct { name: []const u8, value: []const u8 };

    /// Move every object into `main`, as git's `tmp_objdir_migrate`: loose
    /// objects into their fan-out directories, and each pack's files into
    /// `objects/pack` with the index last. A pack is held by a `.keep`
    /// (returned, one per pack) from before its index is published until
    /// the caller lets it go, so nothing prunes it before a ref names it.
    /// The quarantine is gone afterwards; `main` reads what it held, and
    /// the names moved are durable where `main` syncs what it writes.
    pub fn migrate(q: *Quarantine, io: Io, main: *Odb, keeps: *std.ArrayList(keep.Token)) ErrorNamespace.Error!void {
        var dir = try q.objects.get().openDir(io, q.name(), .{ .iterate = true });
        defer dir.close(io);
        // A name moved is the directory's write, wherever the file was
        // synced: durable before the caller names an object by a ref.
        const sync_loose = switch (main.settings().fsync.sync(.loose_object)) {
            .batch, .per_file => true,
            .none, .ordered => false,
        };
        var loose_moved = false;
        var it: fs.Names = .init(dir, false);
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (std.mem.eql(u8, entry.name, "pack") or std.mem.eql(u8, entry.name, "info")) continue;
            if (entry.name.len != 2) continue;
            try q.moveLoose(io, dir, entry.name, sync_loose);
            loose_moved = true;
        }
        // The fan-out directories made for them are names too.
        if (loose_moved and sync_loose) try fs.syncDir(io, q.objects.get());
        if (dir.openDir(io, "pack", .{ .iterate = true })) |pack_dir_in| {
            var pack_in = pack_dir_in;
            defer pack_in.close(io);
            var opened_pack_out = try main.openPackDirectory(io);
            defer opened_pack_out.deinit(io);
            const pack_out = opened_pack_out.borrow().*;
            // Every pack's companions first, its index after them.
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| q.gpa.free(n);
                names.deinit(q.gpa);
            }
            var pit = pack_in.iterate();
            while (try pit.next(io)) |entry| {
                if (entry.kind == .directory) continue;
                if (std.mem.endsWith(u8, entry.name, ".keep")) continue;
                try names.ensureUnusedCapacity(q.gpa, 1);
                names.appendAssumeCapacity(try q.gpa.dupe(u8, entry.name));
            }
            try sorting.stable([]u8, q.gpa, names.items, {}, struct {
                fn lessThan(_: void, a: []u8, b: []u8) bool {
                    return priority(a) < priority(b);
                }
            }.lessThan);
            for (names.items) |n| {
                if (std.mem.endsWith(u8, n, ".idx")) {
                    if (packName(main.objectFormat(), n)) |oid| {
                        // Room first: a token nobody has would hold its
                        // pack for good.
                        try keeps.ensureUnusedCapacity(q.gpa, 1);
                        keeps.appendAssumeCapacity(try keep.Token.open(q.gpa, io, pack_out, oid));
                    }
                }
                try moveFile(io, pack_in, n, pack_out, n);
            }
            if (names.items.len != 0) try pack.syncNames(io, pack_out, main.settings().fsync);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
        try main.refresh(io);
        q.discard(io);
    }

    /// Move the loose objects in `fanout` of the quarantine, `dir`, into the
    /// repository's own, made durable there when `sync` is set.
    fn moveLoose(q: *Quarantine, io: Io, dir: Io.Dir, fanout: []const u8, sync: bool) ErrorNamespace.Error!void {
        var from = try dir.openDir(io, fanout, .{ .iterate = true });
        defer from.close(io);
        try fs.makeDirs(io, q.objects.get(), fanout, q.shared);
        // For reading, as a directory to be synced is opened.
        var to = try q.objects.get().openDir(io, fanout, .{ .iterate = true });
        defer to.close(io);
        var it = from.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            try moveFile(io, from, entry.name, to, entry.name);
        }
        if (sync) try fs.syncDir(io, to);
    }

    /// Remove the quarantine and whatever is still in it.
    pub fn discard(q: *Quarantine, io: Io) void {
        if (!q.open) return;
        q.open = false;
        q.db.deinit(io);
        // As git's tmp_objdir_destroy removes what is left of a refused push.
        fs.removeLeftoverTree(io, q.objects.get(), q.name());
    }

    /// Release everything; a quarantine not migrated is discarded.
    pub fn deinit(q: *Quarantine, io: Io) void {
        q.discard(io);
        q.gpa.free(q.path);
        q.gpa.free(q.objects_path);
        q.* = undefined;
    }
};

/// git's `pack_copy_priority`: a pack's own file first, its index last.
fn priority(name: []const u8) u8 {
    if (!std.mem.startsWith(u8, name, "pack")) return 0;
    if (std.mem.endsWith(u8, name, ".pack")) return 1;
    if (std.mem.endsWith(u8, name, ".idx")) return 3;
    return 2;
}

/// The name a pack's file carries, `pack-<name>.<ext>`.
fn packName(kind: hash.Kind, file: []const u8) ?hash.Oid {
    if (!std.mem.startsWith(u8, file, "pack-")) return null;
    const rest = file["pack-".len..];
    if (rest.len < kind.hexLen()) return null;
    return hash.Oid.parse(kind, rest[0..kind.hexLen()]) catch null;
}

/// Move `from_name` to `to_name`, as git's `finalize_object_file`: an
/// object already there is the same object and is kept.
fn moveFile(io: Io, from: Io.Dir, from_name: []const u8, to: Io.Dir, to_name: []const u8) ErrorNamespace.Error!void {
    if (to.access(io, to_name, .{})) |_| {
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    }
    // A hook's git writes its objects read-only.
    try fs.renameInto(io, from, from_name, to, to_name);
}

const shakedown = @import("shakedown");
const testing_io = @import("../testing/io.zig");
const expect = @import("shakedown").expect;
const airlock_testing = @import("airlock.testing");

test "what a quarantine held is durable under the repository's own names once it is moved" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    const Case = struct { fsync: fs.Fsync, syncs: u32 };
    for ([_]Case{
        .{ .fsync = .off, .syncs = 0 },
        // The pack directory.
        .{ .fsync = .{ .components = fs.Fsync.default.components }, .syncs = 1 },
        // The loose object's directory, and the one that is made in.
        .{ .fsync = .{ .components = .initOne(.loose_object) }, .syncs = 2 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(base, "objects/pack");
        const objects = try tmp.dir.openDir(base, "objects", .{ .iterate = true });
        defer objects.close(base);
        const seam = try airlock_testing.Seam.create(gpa, base, .{});
        defer seam.destroy();
        const io = seam.io();
        var main = try Odb.openAt(gpa, io, objects, .sha1, .{ .fsync = case.fsync });
        defer main.deinit(io);
        var q = try Quarantine.begin(gpa, io, &main, .incoming);
        defer q.deinit(io);
        const loose = try q.db.write(io, .blob, "loose\n");
        const packed_name = hash.Hasher.object(.sha1, "blob", "packed\n");
        {
            var opened = try q.db.openPackDirectory(io);
            defer opened.deinit(io);
            var w = try pack.Writer.open(gpa, io, opened.borrow().*, .{ .kind = .sha1, .object_count = 1 }, .{});
            defer w.deinit(io);
            _ = try w.add(packed_name, .blob, "packed\n");
            _ = try w.finish(io);
        }

        var keeps: std.ArrayList(keep.Token) = .empty;
        defer {
            for (keeps.items) |*token| token.deinit(io);
            keeps.deinit(gpa);
        }
        seam.reset();
        try q.migrate(io, &main, &keeps);
        try expect.equal(case.syncs, seam.count(.sync_dir));
        try std.testing.expect(try main.exists(io, loose));
        try std.testing.expect(try main.exists(io, packed_name));
    }
}

test "what a quarantine holds is synced as its repository's objects are, and not at all where it is thrown away" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const seam = try airlock_testing.Seam.create(gpa, std.testing.io, .{});
    defer seam.destroy();
    const io = seam.io();
    var main = try Odb.openAt(gpa, io, tmp.dir, .sha1, .{ .fsync = .{ .components = .full } });
    defer main.deinit(io);
    for ([_]Quarantine.Purpose{ .incoming, .remerge_diff }) |purpose| {
        errdefer std.debug.print("{t}\n", .{purpose});
        var q = try Quarantine.begin(gpa, io, &main, purpose);
        defer q.deinit(io);
        seam.reset();
        _ = try q.db.write(io, .blob, "loose\n");
        try expect.equal(purpose == .incoming, seam.syncs() > 0);
    }
}

test "a repository's path is quoted among the alternates where the list would be read apart at it" {
    const gpa = std.testing.allocator;
    const delimiter = [_]u8{Io.Dir.path.delimiter};
    const colon = "a" ++ delimiter ++ "b";
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const cases = [_][2][]const u8{
        .{ "/srv/plain", "/srv/plain" },
        .{ "/srv/in \"it", "/srv/in \"it" },
        .{ "/srv/" ++ colon, "\"/srv/" ++ colon ++ "\"" },
        .{ "/srv/\"" ++ colon ++ "\\", "\"/srv/\\\"" ++ colon ++ "\\\\\"" },
        .{ "\"srv", "\"\\\"srv\"" },
    };
    for (cases) |case| {
        const written = try Quarantine.listed(arena, case[0]);
        try std.testing.expectEqualStrings(case[1], written);
        if (written[0] == '"') try std.testing.expectEqualStrings(case[0], (try c_quote.unquote(arena, written)).?.name);
    }
}

test "a quarantine whose migration runs out of memory leaves no pack held" {
    const io = std.testing.io;
    var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
    var fails_at: usize = 0;
    while (true) : (fails_at += 1) {
        var failing = std.testing.FailingAllocator.init(no_resize.allocator(), .{});
        const gpa = failing.allocator();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "objects/pack");
        const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
        defer objects.close(io);
        var main = try Odb.openAt(std.testing.allocator, io, objects, .sha1, .{});
        defer main.deinit(io);
        var q = try Quarantine.begin(gpa, io, &main, .incoming);
        defer q.deinit(io);
        {
            var opened = try q.db.openPackDirectory(io);
            defer opened.deinit(io);
            var w = try pack.Writer.open(gpa, io, opened.borrow().*, .{ .kind = .sha1, .object_count = 1 }, .{});
            defer w.deinit(io);
            _ = try w.add(hash.Hasher.object(.sha1, "blob", "packed\n"), .blob, "packed\n");
            _ = try w.finish(io);
        }

        var keeps: std.ArrayList(keep.Token) = .empty;
        defer keeps.deinit(gpa);
        failing.fail_index = failing.alloc_index + fails_at;
        const migrated = q.migrate(io, &main, &keeps);
        failing.fail_index = std.math.maxInt(usize);
        // As its caller lets them go.
        for (keeps.items) |*token| token.deinit(io);
        var pack_dir = try objects.openDir(io, "pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var it = pack_dir.iterate();
        while (try it.next(io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".keep"));
        if (migrated) |_| break else |err| if (err != error.OutOfMemory) return err;
    }
    // It allocates, so there was somewhere to fail.
    try std.testing.expect(fails_at != 0);
}

test "a cancel at any step of a discarded quarantine leaves nothing of it, and is not dropped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    const Hold = struct {
        objects: Io.Dir,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(h: *@This(), task_io: Io) !void {
            var main = try Odb.openAt(std.testing.allocator, std.testing.io, h.objects, .sha1, .{});
            defer main.deinit(std.testing.io);
            var q = try Quarantine.begin(std.testing.allocator, task_io, &main, .incoming);
            defer q.deinit(task_io);
            _ = try q.db.write(task_io, .blob, "held\n");
        }
        pub fn check(h: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(task_io, result, injected);
            var it = h.objects.iterate();
            while (try it.next(std.testing.io)) |entry| try std.testing.expectEqualStrings("pack", entry.name);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var hold: Hold = .{ .objects = objects };
    try testing_io.everyCancel(gpa, io, &hold);
}

test "a quarantine's loose objects are moved in where the filesystem gives no entry its kind" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(base, "objects/pack");
    const objects = try tmp.dir.openDir(base, "objects", .{ .iterate = true });
    defer objects.close(base);
    var unknown: testing_io.UnknownKinds = .init(base, .{});
    const io = unknown.io();
    var main = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer main.deinit(io);
    var q = try Quarantine.begin(gpa, io, &main, .incoming);
    defer q.deinit(io);
    const oid = try q.db.write(io, .blob, "received\n");
    try std.testing.expect(!try main.exists(io, oid));
    var keeps: std.ArrayList(keep.Token) = .empty;
    defer keeps.deinit(gpa);
    try q.migrate(io, &main, &keeps);
    try std.testing.expect(keeps.items.len == 0);
    try std.testing.expect(try main.existsOwn(io, oid));
    try std.testing.expect(unknown.state.hidden != 0);
}
