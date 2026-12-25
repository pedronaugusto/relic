//! How long a unix socket's path may be. std's `UnixAddress.max_len` is
//! Linux's 108 on every POSIX system, where macOS and the BSDs hold 104, and
//! its `listen` and `connect` copy a path between the two past the address.

const std = @import("std");
const builtin = @import("builtin");

/// Whether a socket at `path` can be listened on or connected to: the
/// system's address holds it and the zero that ends it. Windows takes the
/// path itself.
pub fn fits(path: []const u8) bool {
    return switch (builtin.target.os.tag) {
        .windows => true,
        else => path.len <= longest,
    };
}

/// The longest path that fits, its zero not counted.
const longest = if (std.Io.net.has_unix_sockets and builtin.target.os.tag != .windows)
    @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len - 1
else
    0;

test "a socket's path fits with the zero that ends it, and no byte more" {
    if (builtin.target.os.tag == .windows or !std.Io.net.has_unix_sockets) return error.SkipZigTest;
    var path: [longest + 1]u8 = @splat('p');
    try std.testing.expect(fits(path[0..longest]));
    try std.testing.expect(!fits(&path));
}
