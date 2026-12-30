//! The tests the riscv64 machine runs (`-Dsuite=arch`, ci/workflow.json's
//! `suite_args`): those of the files whose results the instruction set can
//! change, each file whole and no other file's. A file belongs here when
//! relic's code in it reads or writes integers by byte order or bit layout
//! (`readInt`, `writeInt`, `readVarInt`, `@byteSwap`, a native-to-big swap),
//! runs vectors (`@Vector`), or keeps state in atomics (`aegis.Atomic`,
//! `std.atomic`, `@atomicRmw`, `@cmpxchgWeak`): the pack, index, midx,
//! bitmap, commit-graph, reverse-index and reftable codecs, the hashes and
//! the delta, and the paths that count or claim work across tasks. The
//! hashes, varints and delta are named too where they shift by hand. The
//! build's `check-source` holds every code file that does so to this list
//! (ci/source.zig). The rest of the suite is the same Zig on every
//! instruction set, and runs on the other machines; riscv64 under QEMU ran
//! past its 20 minutes with the quick suite (nightly 50581010160). The
//! build compiles this root with a filter for each file it names (build.zig,
//! `rootFilters`), so a file reached from these brings none of its tests.
//! It is its own `relic_core`, as `tests.zig` is: it has every name of
//! `core.zig`, as `core.zig` has it.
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
    for (@typeInfo(core).@"struct".decl_names) |name| if (!@hasDecl(@This(), name)) @compileError("src/arch_tests.zig lacks core's `" ++ name ++ "`");
    for (@typeInfo(@This()).@"struct".decl_names) |name| if (!@hasDecl(core, name)) @compileError("src/arch_tests.zig's `" ++ name ++ "` is not core's");
}

// relic's code that reads or writes by byte order or bit layout, runs
// vectors or keeps atomics, and the hashes, varints and delta.
test {
    _ = @import("archive/archive.zig");
    _ = @import("checkout/checkout.zig");
    _ = @import("codec/delta.zig");
    _ = @import("codec/ewah.zig");
    _ = @import("codec/varint.zig");
    _ = @import("grep.zig");
    _ = @import("hash/hash.zig");
    _ = @import("hash/sha1.zig");
    _ = @import("hash/sha1dc.zig");
    _ = @import("hooks.zig");
    _ = @import("index/index.zig");
    _ = @import("index/folded_names.zig");
    _ = @import("index/untracked.zig");
    _ = @import("lfs/mime_sniff.zig");
    _ = @import("lfs/server.zig");
    _ = @import("lfs/transfer.zig");
    _ = @import("merge/ort.zig");
    _ = @import("odb/accelerators/chunks.zig");
    _ = @import("odb/bitmap.zig");
    _ = @import("odb/commit_graph.zig");
    _ = @import("odb/index_pack.zig");
    _ = @import("odb/midx.zig");
    _ = @import("odb/mtimes.zig");
    _ = @import("odb/odb.zig");
    _ = @import("odb/pack.zig");
    _ = @import("odb/rev_index.zig");
    _ = @import("refs/durability.zig");
    _ = @import("refs/reftable/stack/cache.zig");
    _ = @import("refs/reftable/stack/transaction.zig");
    _ = @import("refs/reftable/table.zig");
    _ = @import("text/encoding.zig");
    _ = @import("text/legacy.zig");
    _ = @import("transport/clone.zig");
    _ = @import("transport/receive_pack.zig");
    _ = @import("wire/credential/cache/daemon.zig");
}
