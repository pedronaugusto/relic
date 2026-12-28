//! The `.gitattributes` and `.gitignore` an index has, for a reader of the
//! working tree's (`attributes.Behind`): the patterns ask what is behind a
//! path, and this answers from the index and its objects.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const attributes = @import("../patterns.zig").attributes;
const Index = @import("index.zig").Index;
const sparse_index = @import("sparse_index.zig");
const Odb = @import("../odb/odb.zig").Odb;

const vtable: attributes.Behind.VTable = .{ .find = find, .read = read };

/// `index` behind the working tree, its objects in `db`. Both are borrowed
/// for as long as the answer is used.
pub fn behind(index: *const Index, db: *Odb) attributes.Behind {
    return .{ .index = index, .objects = db, .vtable = &vtable };
}

fn find(context: *const anyopaque, objects: *anyopaque, io: Io, path: []const u8) attributes.Error!?attributes.Behind.Copy {
    const index: *const Index = @ptrCast(@alignCast(context)); // only `behind` installs `find`, over an Index
    if (index.find(path)) |entry| return .{ .oid = entry.oid, .skip_worktree = entry.skip_worktree };
    if (index.findStage(path, 2)) |ours| return .{ .oid = ours.oid, .skip_worktree = false };
    if (!index.sparse) return null;
    const dir = sparse_index.containing(index, path) orelse return null;
    const db: *Odb = @ptrCast(@alignCast(objects)); // only `behind` installs `find`, over an Odb
    const found = (db.treeEntry(io, dir.oid, path[dir.path.len..]) catch |err| switch (err) {
        error.ObjectNotFound => return null,
        else => |e| return told(e),
    }) orelse return null;
    return .{ .oid = found.oid, .skip_worktree = true };
}

fn read(objects: *anyopaque, gpa: Allocator, io: Io, copy: attributes.Behind.Copy) attributes.Error!?[]u8 {
    const db: *Odb = @ptrCast(@alignCast(objects)); // only `behind` installs `read`, over an Odb
    const found = db.read(io, copy.oid) catch |err| switch (err) {
        error.ObjectNotFound => return null,
        else => |e| return told(e),
    };
    defer db.allocator().free(found.bytes);
    return if (found.type == .blob) try gpa.dupe(u8, found.bytes) else null;
}

/// What the machine refused is told as that, and what is wrong with the copy
/// as `attributes.CopyError` has it.
fn told(err: Odb.Error) attributes.Error {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.InputOutput,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.AccessDenied,
        error.PermissionDenied,
        error.CorruptLooseObject,
        error.CorruptPackEntry,
        error.ObjectNameMismatch,
        error.ObjectTooLarge,
        error.PromisorFetchFailed,
        => |e| e,
        else => error.MalformedObject,
    };
}
