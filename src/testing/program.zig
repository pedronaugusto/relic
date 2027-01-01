//! What the test helpers that run another program share: where that program
//! is, in the environment the helper was given, and the status to end with.
//!
//! Git for Windows can hand a native hook `Path` instead of `PATH`, so the
//! program is found here, by either, before it is started.

const std = @import("std");
const builtin = @import("builtin");
const conduit = @import("conduit");
const Io = std.Io;

/// The status a helper ends with when what it ran ended as `term` says: the
/// same one, or 255, ssh's own, for an end that gives none to pass on.
pub fn status(term: conduit.Term) u8 {
    const code = conduit.exitCode(term) orelse return 255;
    return std.math.cast(u8, code) orelse 255;
}

pub fn path(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) ![]const u8 {
    if (builtin.target.os.tag != .windows) return name;
    if (std.mem.findAny(u8, name, "/\\:") != null) return name;
    const executable = if (std.mem.endsWith(u8, name, ".exe")) name else try arena.print("{s}.exe", .{name});
    var path_value: ?[]const u8 = null;
    for (env.keys()) |key| {
        if (std.ascii.eqlIgnoreCase(key, "PATH")) path_value = env.get(key);
    }
    if (path_value) |value| {
        var dirs = std.mem.splitScalar(u8, value, std.Io.Dir.path.delimiter);
        while (dirs.next()) |raw| {
            const dir = std.mem.trim(u8, raw, "\"");
            if (dir.len == 0) continue;
            const candidate = try std.Io.Dir.path.join(arena, &.{ dir, executable });
            if (Io.Dir.cwd().openFile(io, candidate, .{})) |file| {
                file.close(io);
                return candidate;
            } else |_| {}
        }
    }
    if (std.mem.eql(u8, name, "git")) {
        if (env.get("GIT_EXEC_PATH")) |dir| {
            const candidate = try std.Io.Dir.path.join(arena, &.{ dir, executable });
            if (Io.Dir.cwd().openFile(io, candidate, .{})) |file| {
                file.close(io);
                return candidate;
            } else |_| {}
        }
    }
    return name;
}
