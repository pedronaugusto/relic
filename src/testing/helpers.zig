//! The programs the build makes for the suite, by absolute path. The build
//! hands each to the tests' run (`--preflight-env=RELIC_<PROGRAM>=<path>`),
//! which preflight's runner puts in the tests' environment made absolute: a
//! test hands them to programs it starts elsewhere, where only an absolute
//! path still names them. Not through `build_options`, which made the
//! tests' compile wait on every one of them.

const std = @import("std");
const build_options = @import("build_options");

pub const Program = enum {
    lock_helper,
    filter_helper,
    lfs_transfer_helper,
    upload_pack_helper,
    receive_pack_helper,
    upload_archive_helper,
    hook_fixture,
    fake_ssh_helper,
    lfs_test_tool,
    process_fixture,
    remote_helper,
    lfs_agent,
};

/// One program's path, resolved once.
const Resolved = struct {
    /// Unresolved, being resolved, resolved.
    state: std.atomic.Value(u8) = .init(0),
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
};

var resolved: std.EnumArray(Program, Resolved) = .initFill(.{});

/// The variable the run names `program`'s path by: `RELIC_` and its name
/// in capitals (`RELIC_LOCK_HELPER`), as `build.zig` hands it.
pub fn variable(comptime program: Program) []const u8 {
    comptime {
        var name: [@tagName(program).len]u8 = undefined;
        _ = std.ascii.upperString(&name, @tagName(program));
        const fixed = name;
        return "RELIC_" ++ &fixed;
    }
}

/// `program`'s absolute path, read from the tests' environment on first use
/// and kept for the rest of the run.
pub fn path(comptime program: Program) []const u8 {
    const entry = resolved.getPtr(program);
    if (entry.state.load(.acquire) != 2) {
        if (entry.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            entry.len = given(variable(program), &entry.buffer);
            entry.state.store(2, .release);
        } else while (entry.state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return entry.buffer[0..entry.len];
}

fn given(name: []const u8, buffer: []u8) usize {
    var env = std.testing.environ.createMap(std.heap.page_allocator) catch |err|
        std.debug.panic("the tests' environment cannot be read: {t}", .{err});
    defer env.deinit();
    const value = env.get(name) orelse
        std.debug.panic("{s} is not in the tests' environment: build.zig hands it to the tests' run (--preflight-env), which preflight's runner reads", .{name});
    if (!std.Io.Dir.path.isAbsolute(value)) std.debug.panic("{s}: {s} is not absolute, as preflight's runner makes it", .{ name, value });
    if (value.len > buffer.len) std.debug.panic("{s}: the path is longer than a path can be", .{name});
    @memcpy(buffer[0..value.len], value);
    return value.len;
}

test "each helper's path is absolute and names the program the build made for it" {
    inline for (@typeInfo(Program).@"enum".field_names) |name| {
        const program = @field(Program, name);
        const absolute_path = path(program);
        try std.testing.expect(std.Io.Dir.path.isAbsolute(absolute_path));
        try std.testing.expectEqual(absolute_path.ptr, path(program).ptr);
        try std.Io.Dir.cwd().access(std.testing.io, absolute_path, .{});
    }
    try std.testing.expectEqualStrings("RELIC_LOCK_HELPER", variable(.lock_helper));
}

test "the tests' compile names no helper's path, so it waits on none of them: each comes with the run" {
    inline for (@typeInfo(Program).@"enum".field_names) |name| {
        try std.testing.expect(!@hasDecl(build_options, name ++ "_path"));
    }
}
