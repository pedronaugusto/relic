//! PROBE, not for landing: macOS fd guards on the test repositories' directories, so code
//! that closes one it does not own dies with EXC_GUARD and a crash report naming its stack,
//! and a report when a copy's source has lost its `.git`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const on = builtin.target.os.tag == .macos;
extern "c" fn change_fdguard_np(fd: c_int, guard: ?*const u64, guardflags: c_uint, nguard: ?*const u64, nguardflags: c_uint, fdflagsp: ?*c_int) c_int;
const GUARD_CLOSE: c_uint = 1 << 0;
const GUARD_DUP: c_uint = 1 << 1;
// xnu refuses a guard without GUARD_DUP (GUARD_REQUIRED).
const flags_on: c_uint = GUARD_CLOSE | GUARD_DUP;
const id: u64 = 0x72656c6963_6664;

pub fn guard(dir: Io.Dir) void {
    if (!on) return;
    var flags: c_int = 0;
    if (change_fdguard_np(dir.handle, null, 0, &id, flags_on, &flags) != 0)
        std.debug.print("PROBE fdguard: guarding fd {d} failed, errno {d}\n", .{ dir.handle, std.c._errno().* });
}

pub fn unguard(dir: Io.Dir) void {
    if (!on) return;
    var flags: c_int = std.c.FD_CLOEXEC;
    _ = change_fdguard_np(dir.handle, &id, flags_on, null, 0, &flags);
}

pub fn guardTmp(tmp: *const std.testing.TmpDir) void {
    guard(tmp.dir);
    guard(tmp.parent_dir);
}

pub fn unguardTmp(tmp: *const std.testing.TmpDir) void {
    unguard(tmp.dir);
    unguard(tmp.parent_dir);
}

/// Says what `source`'s directory handle now names where it has no `.git`.
pub fn reportLost(io: Io, tmp: *const std.testing.TmpDir, dir: Io.Dir) void {
    if (dir.statFile(io, ".git", .{})) |_| return else |_| {}
    var here: [Io.Dir.max_path_bytes]u8 = undefined;
    const now: []const u8 = if (on) named: {
        if (std.c.fcntl(dir.handle, std.c.F.GETPATH, &here) != 0) break :named "(F_GETPATH failed)";
        break :named std.mem.sliceTo(&here, 0);
    } else "(not macOS)";
    var expected: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&expected, ".zig-cache/tmp/{s}", .{&tmp.sub_path}) catch unreachable;
    const exists = if (Io.Dir.cwd().statFile(io, path, .{})) |_| true else |_| false;
    var git_buf: [80]u8 = undefined;
    const git_path = std.fmt.bufPrint(&git_buf, "{s}/.git", .{path}) catch unreachable;
    const git_exists = if (Io.Dir.cwd().statFile(io, git_path, .{})) |_| true else |_| false;
    std.debug.print("PROBE lost: source fd {d} (dir) / {d} (tmp.dir) names {s}; its path {s} exists {}, .git there {}\n", .{ dir.handle, tmp.dir.handle, now, path, exists, git_exists });
}
