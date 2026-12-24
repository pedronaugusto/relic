//! The allocator tasks share where the caller's own need not be thread-safe.
//! Package plumbing, reached by no public name.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// An allocator for tasks that allocate, one call at a time, so that it
/// need not be thread-safe itself.
pub const LockedAllocator = struct {
    child: aegis.BlockingGuarded(Allocator),
    io: Io,

    /// The allocator the tasks take, for as long as `l` stays where it is.
    pub fn allocator(l: *LockedAllocator) Allocator {
        return .{ .ptr = l, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const l: *LockedAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` installs it, on a LockedAllocator
        var child = l.child.acquireUncancelable(l.io);
        defer child.deinit(l.io);
        return child.value().rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const l: *LockedAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` installs it, on a LockedAllocator
        var child = l.child.acquireUncancelable(l.io);
        defer child.deinit(l.io);
        return child.value().rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const l: *LockedAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` installs it, on a LockedAllocator
        var child = l.child.acquireUncancelable(l.io);
        defer child.deinit(l.io);
        return child.value().rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const l: *LockedAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` installs it, on a LockedAllocator
        var child = l.child.acquireUncancelable(l.io);
        defer child.deinit(l.io);
        child.value().rawFree(memory, alignment, ret_addr);
    }
};
