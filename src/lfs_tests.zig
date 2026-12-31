//! relic_lfs's tests: the module's root, files and tests, and the LFS tests
//! of what the core does with LFS supplied (a clone through git-lfs's
//! filters, a snapshot, a configuration an LFS server teaches). `tests.zig`
//! names them.

const std = @import("std");
const builtin = @import("builtin");
const lfs = @import("lfs/lfs.zig");
const api_mod = @import("lfs/api.zig");
/// The module's root.
const root = @import("lfs.zig");

test "the plumbing is relic_lfs's own: no public name reaches it" {
    try std.testing.expect(!@hasDecl(lfs, "go_text"));
    try std.testing.expect(!@hasDecl(lfs, "time_text"));
    try std.testing.expect(!@hasDecl(lfs, "mime_sniff"));
    try std.testing.expect(!@hasDecl(api_mod, "timeoutsFor"));
    try std.testing.expect(!@hasField(api_mod.Exchange, "response"));
    try std.testing.expect(!@hasField(api_mod.Exchange, "diagnostics"));
    // An exchange's network state and the client's transports are the
    // module's own types, named by no public declaration.
    try std.testing.expect(!@hasDecl(api_mod, "ExchangeState"));
    try std.testing.expect(!@hasDecl(api_mod, "TransportPool"));
}

test {
    // Every module the API reaches, one level down as well as at the top,
    // so that every file under the root is scanned and its tests run.
    namespaces(root, 1);
    if (builtin.is_test) {
        // the plumbing the module keeps to itself
        _ = @import("lfs/go_text.zig");
        _ = @import("lfs/time_text.zig");
        _ = @import("lfs/mime_sniff.zig");
        _ = @import("lfs/input.zig");
        _ = @import("lfs/settings.zig");
        _ = @import("lfs/clone.zig");
        _ = @import("lfs/filter.zig");
        _ = @import("lfs/locks.zig");
        _ = @import("lfs/files.zig");
        _ = @import("lfs/fsck.zig");
        _ = @import("lfs/pointers.zig");
        _ = @import("lfs/prune.zig");
        _ = @import("lfs/track.zig");
        _ = @import("lfs/transfer.zig");
        _ = @import("lfs/netrc.zig");
        _ = @import("lfs/ssh.zig");
        _ = @import("lfs/custom.zig");
        _ = @import("testing/lfs.zig");
        _ = @import("lfs/lfs_test.zig");
        _ = @import("lfs/api_test.zig");
        _ = @import("lfs/transfer_test.zig");
        _ = @import("lfs/locks_test.zig");
        _ = @import("lfs/track_test.zig");
        _ = @import("lfs/files_test.zig");
        _ = @import("lfs/fsck_test.zig");
        _ = @import("lfs/prune_test.zig");
        _ = @import("lfs/guarantees_test.zig");
        _ = @import("lfs/json_test.zig");
        _ = @import("lfs/push_test.zig");
        _ = @import("lfs/ssh_test.zig");
        _ = @import("lfs/custom_test.zig");
        _ = @import("lfs/clone_test.zig");
        _ = @import("lfs/snapshot_test.zig");
        _ = @import("lfs/stash_test.zig");
        _ = @import("lfs/partial_test.zig");
        _ = @import("lfs/filter_test.zig");
        _ = @import("lfs/clone_config_test.zig");
        _ = @import("lfs/config_refresh_test.zig");
        _ = @import("lfs/server.zig");
        _ = @import("lfs/server/transfer.zig");
        _ = @import("lfs/server_test.zig");
        _ = @import("lfs/server/transfer_test.zig");
    }
}

/// Each container `T` declares, and each one those declare to `depth` levels,
/// analysed: a file's namespace is scanned when its container is, and its
/// tests are found then. No function is referenced, so this compiles none:
/// a test part compiles what its tests call. Every public function is
/// compiled once by preflight's compiled roots (check and lint), which
/// reference each public declaration of each module the package exports and
/// each test root, at any depth.
fn namespaces(comptime T: type, comptime depth: u8) void {
    inline for (@typeInfo(T).@"struct".decl_names) |name| {
        if (@TypeOf(@field(T, name)) == type) {
            const D = @field(T, name);
            if (depth > 0 and @typeInfo(D) == .@"struct") namespaces(D, depth - 1);
        }
    }
}
