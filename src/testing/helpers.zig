//! The programs the build makes for the suite, by absolute path. The build
//! hands each to the tests' run (`--preflight-env=RELIC_<PROGRAM>=<path>`),
//! which preflight's runner puts in the tests' environment made absolute: a
//! test hands them to programs it starts elsewhere, where only an absolute
//! path still names them. Not through `build_options`, which made the
//! tests' compile wait on every one of them.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const build_options = @import("build_options");
const testgit = @import("git.zig");

pub const Program = enum {
    lock_helper,
    filter_helper,
    lfs_transfer_helper,
    upload_pack_helper,
    receive_pack_helper,
    upload_archive_helper,
    hooks_host,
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
    return comptime capitals: {
        var name: [@tagName(program).len]u8 = undefined;
        _ = std.ascii.upperString(&name, @tagName(program));
        const fixed = name;
        break :capitals "RELIC_" ++ fixed;
    };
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
    const value = testgit.runGiven(name, buffer) orelse
        std.debug.panic("{s} is not in the tests' environment: build.zig hands it to the tests' run (--preflight-env), which preflight's runner reads", .{name});
    if (!std.Io.Dir.path.isAbsolute(value)) std.debug.panic("{s}: {s} is not absolute, as preflight's runner makes it", .{ name, value });
    return value.len;
}

test "each helper's path is absolute and names the program the build made for it" {
    inline for (@typeInfo(Program).@"enum".field_names) |name| {
        const program = @field(Program, name);
        const absolute_path = path(program);
        try std.testing.expect(std.Io.Dir.path.isAbsolute(absolute_path));
        try expect.equal(absolute_path.ptr, path(program).ptr);
        try std.Io.Dir.cwd().access(std.testing.io, absolute_path, .{});
    }
    try std.testing.expectEqualStrings("RELIC_LOCK_HELPER", variable(.lock_helper));
}

test "the tests' compile names no helper's path, so it waits on none of them: each comes with the run" {
    inline for (@typeInfo(Program).@"enum".field_names) |name| {
        try std.testing.expect(!@hasDecl(build_options, name ++ "_path"));
    }
}

test "relic's four servers and its host of hooks are one program, copied to each one's name: each compiled the relic module again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const servers = [_]struct { Program, []const u8 }{
        .{ .upload_pack_helper, "relic-upload-pack" },
        .{ .receive_pack_helper, "relic-receive-pack" },
        .{ .upload_archive_helper, "relic-upload-archive" },
        .{ .lfs_transfer_helper, "relic-lfs-transfer-helper" },
        .{ .hooks_host, "relic-hooks-host" },
    };
    const first = try std.Io.Dir.cwd().readFileAlloc(io, path(servers[0][0]), gpa, .unlimited);
    defer gpa.free(first);
    inline for (servers) |server| {
        const base = std.Io.Dir.path.basename(path(server[0]));
        try std.testing.expect(std.mem.startsWith(u8, base, server[1]));
        try std.testing.expectEqualStrings(builtin.target.exeFileExt(), base[server[1].len..]);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path(server[0]), gpa, .unlimited);
        defer gpa.free(bytes);
        try std.testing.expect(std.mem.eql(u8, first, bytes));
    }
}
