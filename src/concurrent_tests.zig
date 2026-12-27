//! The tests ThreadSanitizer runs (`test-concurrent`, preflight's
//! `hardened-tsan`): those of the files where relic's own code runs work
//! at once, each file whole and no other file's. A file belongs here when
//! relic's code in it starts tasks, groups or threads, or its own tests run
//! relic's operations against each other; and a suite belongs here when
//! its tests drive those paths (parallel checkout, index-pack and grep,
//! several remotes fetched at once, the daemons, keepalives beside a pack).
//! A suite that starts a task only to play a server or a peer, or to cancel
//! an operation, stays out: TSan would race the stand-in, not relic. The
//! build's `check-source` holds every code file that starts work to this list
//! (ci/source.zig); a suite is named here by whoever makes its tests drive
//! such a path. The build compiles this root with a filter for each file
//! it names (build.zig, `rootFilters`), so a file reached from these
//! brings none of its tests: the whole of the rest ran past the hosted
//! job's 20 minutes under ThreadSanitizer's slowdown. It is its own
//! `relic_core`, as `tests.zig` is: it has every name of `core.zig`, as
//! `core.zig` has it.
const core = @import("core.zig");

pub const repo = core.repo;
pub const hash = core.hash;
pub const object = core.object;
pub const odb = core.odb;
pub const refs = core.refs;
pub const config = core.config;
pub const index = core.index;
pub const worktree = core.worktree;
pub const diff = core.diff;
pub const rev_walk = core.rev_walk;
pub const merge = core.merge;
pub const commit = core.commit;
pub const transport = core.transport;
pub const submodule = core.submodule;
pub const patch = core.patch;
pub const grep = core.grep;
pub const archive = core.archive;
pub const pretty = core.pretty;
pub const clean = core.clean;
pub const fast = core.fast;
pub const maintenance = core.maintenance;
pub const checkout = core.checkout;
pub const codec = core.codec;
pub const discover = core.discover;
pub const fs = core.fs;
pub const hooks = core.hooks;
pub const mail = core.mail;
pub const names = core.names;
pub const patterns = core.patterns;
pub const process = core.process;
pub const report = core.report;
pub const stage = core.stage;
pub const text = core.text;
pub const walk = core.walk;
pub const wire = core.wire;
pub const http_backend = core.http_backend;
pub const contract = core.contract;

comptime {
    for (@typeInfo(core).@"struct".decl_names) |name| if (!@hasDecl(@This(), name)) @compileError("src/concurrent_tests.zig lacks core's `" ++ name ++ "`");
    for (@typeInfo(@This()).@"struct".decl_names) |name| if (!@hasDecl(core, name)) @compileError("src/concurrent_tests.zig's `" ++ name ++ "` is not core's");
}

// relic's code that starts tasks, groups or threads, or whose own tests run
// its operations against each other.
test {
    _ = @import("checkout/checkout.zig");
    _ = @import("checkout/fsmonitor.zig");
    _ = @import("fs/fs.zig");
    _ = @import("fs/unix_socket.zig");
    _ = @import("grep.zig");
    _ = @import("hooks.zig");
    _ = @import("lfs/server.zig");
    _ = @import("lfs/transfer.zig");
    _ = @import("odb/index_pack.zig");
    _ = @import("odb/keep.zig");
    _ = @import("odb/odb.zig");
    _ = @import("refs/refs.zig");
    _ = @import("submodule/submodule.zig");
    _ = @import("transport/fetch.zig");
    _ = @import("transport/in_process.zig");
    _ = @import("transport/receive_pack.zig");
    _ = @import("transport/upload_pack.zig");
    _ = @import("wire/connection.zig");
    _ = @import("wire/credential/cache.zig");
    _ = @import("wire/credential/cache/daemon.zig");
    _ = @import("wire/dumb_http.zig");
}

// The suites that drive those paths.
test {
    _ = @import("checkout/checkout_test.zig");
    _ = @import("grep_test.zig");
    _ = @import("lfs/transfer_test.zig");
    _ = @import("refs/reftable/stack_test.zig");
    _ = @import("testing/concurrency.zig");
    _ = @import("testing/local_push_keep.zig");
    _ = @import("testing/pack_keep.zig");
    _ = @import("testing/pack_write.zig");
    _ = @import("transport/fetch_parallel_test.zig");
    _ = @import("transport/receive_pack_test.zig");
    _ = @import("transport/upload_pack_test.zig");
    _ = @import("wire/credential_test.zig");
}
