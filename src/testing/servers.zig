//! relic's servers as one program, for the suite: its upload-pack, receive-pack,
//! upload-archive and LFS transfer agent, and a host of hooks, each run by the name the build copies the
//! program to (`build.zig`), so real git and relic hand it the arguments they hand
//! git's own. One program because each of the four compiled the relic module again:
//! on a cold Windows Debug job, 33 s to 51 s apiece, 166 s of a shard's compile for
//! one program's worth of code (relic E2 ci 49334049605). The copies are byte for
//! byte the same program (`testing/helpers.zig` holds that).

const std = @import("std");
const upload_pack = @import("upload_pack.zig");
const receive_pack = @import("receive_pack.zig");
const upload_archive = @import("upload_archive.zig");
const lfs_transfer = @import("lfs/transfer.zig");
const hooks_host = @import("hooks_host.zig");

/// Each server by the name it runs as: the one the build gives its copy, without the
/// target's executable extension.
pub const names = [_][]const u8{ "relic-upload-pack", "relic-receive-pack", "relic-upload-archive", "relic-lfs-transfer-helper", "relic-hooks-host" };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const base = std.Io.Dir.path.basename(args[0]);
    const name = if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - ".exe".len] else base;
    if (std.mem.eql(u8, name, names[0])) return upload_pack.main(init);
    if (std.mem.eql(u8, name, names[1])) return receive_pack.main(init);
    if (std.mem.eql(u8, name, names[2])) return upload_archive.main(init);
    if (std.mem.eql(u8, name, names[3])) return lfs_transfer.main(init);
    if (std.mem.eql(u8, name, names[4])) return hooks_host.main(init);
    std.debug.panic("relic's test servers: run as {s}, which names none of them: the build copies this program to each server's name", .{base});
}
