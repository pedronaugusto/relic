//! The loose objects a database wrote whose names are not durable yet, made so.

const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const fs = @import("../fs/fs.zig");
const opening = @import("open.zig");
const storage = @import("state.zig");

/// Errors from `sync`.
pub const Error = Io.Dir.OpenError || fs.SyncError;

/// `Odb.syncBatch`, with only the errors it can meet: a ref transaction
/// makes the objects durable, and its own errors hold these. `dir` is the
/// database's own `objects`.
pub fn sync(data: *storage.Data, dir: Io.Dir, io: Io) Error!void {
    // What a batch wrote is noted here, so nothing noted is nothing to do,
    // whatever the policy is now.
    if (data.unsynced_fanouts.count() == 0 and !data.unsynced_objects_dir) return;
    var fanouts = data.unsynced_fanouts.iterator(.{});
    while (fanouts.next()) |byte| {
        const name = std.fmt.hex(aegis.int.narrow(u8, byte) orelse aegis.assert.never("the set holds the 256 fan-outs, each named by a byte"));
        // One gone took no object with it: git's `prune-packed`, and
        // this database's, remove a directory once a pack holds all it
        // had.
        var sub = try opening.openDirectory(io, dir, &name);
        if (sub) |*opened| {
            defer opened.deinit(io);
            try fs.syncDir(io, opened.borrow().*);
        }
        data.unsynced_fanouts.unset(byte);
    }
    if (data.unsynced_objects_dir) {
        try fs.syncDir(io, dir);
        data.unsynced_objects_dir = false;
    }
}
