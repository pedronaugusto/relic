//! The quick form of `tests.zig` (`-Dsuite=quick`, the ci tier's): the core's
//! files and their own tests, and relic's public root compiled among them,
//! without the suites that compare relic with git, sweep its crash and
//! cancel points or run its properties (each `_test.zig` and `testing/`
//! file), which `tests.zig` holds and the release and nightly tiers run. Of
//! those it holds the rules every options struct keeps, decided as it
//! compiles, and on macOS the crash sweeps, which run there in Debug alone.
//! It is its own `relic_core`, as `tests.zig` is: it has every name of `core.zig`,
//! as `core.zig` has it.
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
    for (@typeInfo(core).@"struct".decl_names) |name| if (!@hasDecl(@This(), name)) @compileError("src/tests.zig lacks core's `" ++ name ++ "`");
    for (@typeInfo(@This()).@"struct".decl_names) |name| if (!@hasDecl(core, name)) @compileError("src/tests.zig's `" ++ name ++ "` is not core's");
}
const std = @import("std");
const builtin = @import("builtin");
const relic = @import("relic.zig");

test "the plumbing is relic's own: no public name reaches it" {
    try std.testing.expect(!@hasDecl(odb, "varint"));
    try std.testing.expect(!@hasDecl(index, "ewah"));
    try std.testing.expect(!@hasDecl(rev_walk, "ere"));
    try std.testing.expect(!@hasDecl(worktree, "platstat"));
    try std.testing.expect(!@hasDecl(transport, "httpclient"));
    try std.testing.expect(!@hasDecl(transport, "httpauth"));
    try std.testing.expect(!@hasDecl(transport, "tls"));
    try std.testing.expect(!@hasDecl(transport, "client_cert"));
}

// relic_lfs's tests.
test {
    _ = @import("quick_lfs_tests.zig");
}

// The core's own tests: its facades keep the contract.
test {
    _ = @import("core.zig");
}

test {
    _ = @import("testing/policy_options.zig");
    // Every module the API reaches, one level down as well as at the top,
    // so that every file under the root is scanned and its tests run.
    namespaces(relic, 1);
    if (@import("build_options").quick_crash_sweeps) _ = @import("testing/crash.zig");
    if (builtin.is_test) {
        // the plumbing the API keeps to itself: reached by no public name,
        // so named here for its tests to run
        _ = @import("codec/varint.zig");
        _ = @import("codec/rows.zig");
        _ = @import("object/crud.zig");
        _ = @import("odb/keep.zig");
        _ = @import("odb/quarantine.zig");
        _ = @import("maintenance/server_info.zig");
        _ = @import("walk/walk.zig");
        _ = @import("walk/input.zig");
        _ = @import("wire/credential/store.zig");
        _ = @import("names/ref.zig");
        _ = @import("discover/format.zig");
        _ = @import("discover/gitfile.zig");
        _ = @import("discover/directory.zig");
        _ = @import("codec/ewah.zig");
        _ = @import("text/ere.zig");
        _ = @import("text/line_pattern.zig");
        _ = @import("text/percent.zig");
        _ = @import("text/urlmatch.zig");
        _ = @import("text/decimal.zig");
        _ = @import("text/ctype.zig");
        _ = @import("text/order.zig");
        _ = @import("sorting.zig");
        _ = @import("testing/lfs/answer.zig");
        _ = @import("text/quote.zig");
        _ = @import("fs/stat.zig");
        _ = @import("fs/disk_names.zig");
        _ = @import("config/write.zig");
        _ = @import("stage/remove.zig");
        _ = @import("stage/move.zig");
        // each parser's documented guarantees, as properties
        _ = @import("diff/blame/ignore.zig");
        _ = @import("diff/line_range.zig");
        _ = @import("commit/commit.zig");
        _ = @import("merge/merge.zig");
        _ = @import("patch/patch.zig");
        _ = @import("refs/refs.zig");
        _ = @import("refs/reftable/table.zig");
        _ = @import("wire/pinned_key.zig");
        _ = @import("wire/hidden.zig");
        _ = @import("wire/promisors.zig");
        _ = @import("wire/credential/cache.zig");
    }
}

test {
    _ = @import("index/folded_names.zig");
    _ = @import("index/untracked.zig");
    _ = @import("refs/packed.zig");
}

// Keep every moved source-test family explicit for the shared reachability gate.
test {
    _ = @import("commit/notes.zig");
    _ = @import("worktree/reset.zig");
    _ = @import("commit/todo.zig");
    _ = @import("text/c_quote.zig");
    _ = @import("text/glob.zig");
    _ = @import("diff/patch_id.zig");
    _ = @import("diff/pickaxe.zig");
    _ = @import("diff/check.zig");
    _ = @import("diff/similarity.zig");
    _ = @import("diff/moved.zig");
    _ = @import("checkout/filter.zig");
    _ = @import("codec/delta.zig");
    _ = @import("rebase/rebase.zig");
    _ = @import("commit/sequencer.zig");
    _ = @import("commit/stash.zig");
    _ = @import("config/user_config.zig");
    _ = @import("fast/exporter.zig");
    _ = @import("fast/importer.zig");
    _ = @import("grep.zig");
    _ = @import("hash/sha1dc.zig");
    _ = @import("merge/rerere.zig");
    _ = @import("merge/three_way.zig");
    _ = @import("odb/bitmap.zig");
    _ = @import("odb/mtimes.zig");
    _ = @import("odb/commit_graph.zig");
    _ = @import("odb/midx.zig");
    _ = @import("patch/range_diff.zig");
    _ = @import("patterns/attributes.zig");
    _ = @import("patterns/ignore.zig");
    _ = @import("patterns/sparse.zig");
    _ = @import("pretty/refs.zig");
    _ = @import("process/program.zig");
    _ = @import("refs/reflog.zig");
    _ = @import("refs/reftable/stack/transaction.zig");
    _ = @import("refs/reftable/stack/cache.zig");
    _ = @import("repo/safe.zig");
    _ = @import("repo/state.zig");
    _ = @import("report/progress.zig");
    _ = @import("report/warning.zig");
    _ = @import("transport/clone.zig");
    _ = @import("transport/fetch.zig");
    _ = @import("transport/partial.zig");
    _ = @import("transport/push.zig");
    _ = @import("wire/auth.zig");
    _ = @import("wire/client_cert.zig");
    _ = @import("wire/url.zig");
    _ = @import("merge/strategy.zig");
    _ = @import("merge/subtree_shift.zig");
    _ = @import("object/fsck.zig");
    _ = @import("text/date.zig");
    _ = @import("odb/abbrev.zig");
    _ = @import("odb/index_pack.zig");
    _ = @import("diff/binary.zig");
    _ = @import("mail/mail.zig");
    _ = @import("mail/format.zig");
    _ = @import("text/whitespace.zig");
    _ = @import("config/color.zig");
    _ = @import("patterns/pathspec.zig");
    _ = @import("pretty/pretty.zig");
    _ = @import("rev_walk/bisect.zig");
    _ = @import("rev_walk/describe.zig");
    _ = @import("rev_walk/mailmap.zig");
    _ = @import("walk/shallow.zig");
    _ = @import("pretty/shortlog.zig");
    _ = @import("discover/gitlink.zig");
    _ = @import("config/gitmodules.zig");
    _ = @import("transport/bundle.zig");
    _ = @import("wire/connection.zig");
    _ = @import("wire/fetch_pack.zig");
    _ = @import("wire/filter_spec.zig");
    _ = @import("wire/http_settings.zig");
    _ = @import("codec/pkt_line.zig");
    _ = @import("wire/protocol.zig");
    _ = @import("wire/refspec.zig");
    _ = @import("wire/remote.zig");
    _ = @import("wire/send_pack.zig");
    _ = @import("wire/side_band.zig");
    _ = @import("wire/smart_http.zig");
    _ = @import("wire/ssh.zig");
    _ = @import("transport/upload_pack.zig");
    _ = @import("transport/receive_pack.zig");
    _ = @import("transport/alternate_refs.zig");
    _ = @import("transport/connected.zig");
    _ = @import("archive/archive.zig");
    _ = @import("archive/remote.zig");
    _ = @import("transport/http_backend.zig");
    _ = @import("text/unicode_width.zig");
    _ = @import("checkout/convert.zig");
    _ = @import("checkout/dir_scan.zig");
    _ = @import("names/path.zig");
    _ = @import("worktree/sparse_checkout.zig");
    _ = @import("diff/driver.zig");
    _ = @import("diff/words.zig");
    _ = @import("diff/common_tail.zig");
    _ = @import("merge/octopus.zig");
    _ = @import("merge/put_back.zig");
    _ = @import("transport/remote_helper.zig");
    _ = @import("wire/policy.zig");
    _ = @import("text/encoding.zig");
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
