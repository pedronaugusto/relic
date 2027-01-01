# relic

[![CI](https://github.com/pedronaugusto/relic/actions/workflows/ci.yml/badge.svg)](https://github.com/pedronaugusto/relic/actions/workflows/ci.yml)

relic is git as a Zig library: objects, packs, refs, the index, the working
tree and diffs; fetch, clone and push over HTTP(S), ssh and local paths;
merge, cherry-pick, revert and rebase; hooks, filters, signing, submodules,
stash; LFS with locks. What it lays down is what git reads back, so a program
that needs a repository can have one in process.

Its architecture is described in [docs/design.md](docs/design.md).

## Install

```sh
zig fetch --save "git+https://github.com/pedronaugusto/relic#v0.34.0"
```

```zig
const relic_dep = b.dependency("relic", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("relic", relic_dep.module("relic"));
```

Git LFS and the network are modules your `build.zig` asks for, where the
program uses them:

```zig
const relic = @import("relic"); // relic's build.zig, at the top of yours

// Git LFS:
exe.root_module.addImport("relic_lfs", relic.lfs(relic_dep) orelse return);
// HTTP(S) and git:// remotes, and Git LFS over HTTP(S):
exe.root_module.addImport("relic_net", relic.net(relic_dep) orelse return);
```

Each returns null while a package it needs is not fetched yet, on the first
build: return from `build`, and Zig fetches it and runs `build` again. A
program that asks for neither fetches none of those packages. `relic_lfs.server`,
a handler for uplink's server, needs `net` asked for too.

relic has no build options. What a program reaches is chosen where it calls
relic: every operation that reaches a remote (clone, fetch, push,
ls-remote, a submodule's update, a lazy fetch, a bundle URI, Git LFS's
transfers and locks) takes a `transport.Means`, required, whose two fields
each program states:

<!-- BEGIN GENERATED zig build docs -- means -->
```zig
.means = .{ .programs = programs, .network = &relic_net.network },
```
<!-- END GENERATED -->

`programs` is the permission to run ssh, remote helpers, credential helpers
and proxy commands, or `null` for none. `network` is the engines that reach
a remote over relic's own sockets, `relic_net.network`, over
[uplink](https://github.com/pedronaugusto/uplink) and
[cloak](https://github.com/pedronaugusto/cloak), or `null`: then an `http`
or `https` remote, an LFS server over HTTP(S) among them, is
`error.HttpUnavailable`, and a `git://` remote reached over TCP is
`error.DaemonUnavailable`. `.means = .none` is both `null`: local
repositories, bundles and the file system alone. A program that never names
`relic_net` compiles neither uplink nor cloak (`bay check-offline` proves it).

Zig 0.17.1, and for the tests that compare with git, a `git` on the path: 2.56.1
or newer. With none those tests are skipped; with an older one the test run
stops and names both releases.

Correctness is held to git's latest release, 2.56.1 today, and checked by hand
against git's main branch; no older git is part of the tests.

## Stability

relic is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.29 to 0.30), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

The block below is a region of [`examples/usage.zig`](examples/usage.zig),
which `bay examples` builds and runs. CI compares the two.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const relic = @import("relic");

// Create a repository. `HEAD`, `config`, `objects/` and `refs/` land on
// the disk and git reads what is written.
var repo = try relic.repo.Repository.create(gpa, io, dir, .{
    .default_branch = "main",
    .object_format = .sha1,
});
defer repo.deinit(io);

try dir.writeFile(io, .{ .sub_path = "README.md", .data = "# a project\n" });
try dir.createDirPath(io, "src");
try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
try dir.writeFile(io, .{ .sub_path = "build.log", .data = "not staged\n" });

// The ignore rules, the attributes and the settings come from the
// repository, because `core.autocrlf` and a `text=auto` line decide the
// bytes a blob holds and therefore its name. No filter runs here: `.none`
// says so. A repository whose attributes name one is given `.configured`,
// and `programs` to run it.
var state = try repo.loadWorktree(io, .{ .filters = .none });
defer state.deinit(io);
const rules = state.rules();

// Stage the working tree. An entry whose recorded stat still matches is
// neither opened nor hashed, so a second call over an unchanged tree
// costs a walk and nothing else.
var locked = try repo.lockIndex(io);
defer locked.deinit(io);
const staged = try relic.worktree.engine.addAll(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
std.debug.assert(staged.added == 3);

// Write the tree, through the cache tree, and the index that describes
// it. `index.lock` was held from the read on; a lock another writer
// holds is `error.LockHeld` and is never broken.
const tree = try relic.worktree.engine.writeTree(gpa, io, &locked.index, repo.objectDatabase());
try locked.commit(io);

// A commit object, with no ref moved: moving one is a transaction.
const commit = try repo.writeCommit(io, .{
    .tree = tree,
    .author = who,
    .committer = who,
    .message = "first commit\n",
}, .{});

// Move the branch under its lock, then append the reflog. A runner of
// `repo.hookRunner` would be told of the move; `null` runs no hook.
var tx = repo.beginRefs(null);
defer tx.deinit(io);
try tx.update("refs/heads/main", .{ .direct = commit }, .must_not_exist);
try tx.commit(io, .{ .who = who, .message = "commit (initial): first commit" });

// Read it back through the front door.
const head = (try repo.head(io)).?;
defer gpa.free(head.name);
std.debug.assert(std.mem.eql(u8, head.name, "refs/heads/main"));
std.debug.assert(head.oid.eql(commit));

// Change a file, stage it, and write a second tree.
try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {\n    work();\n}\n" });
_ = try relic.worktree.engine.addAll(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
const second = try relic.worktree.engine.writeTree(gpa, io, &locked.index, repo.objectDatabase());

// What changed, as values rather than as text.
var changes = try relic.diff.tree(gpa, io, repo.objectDatabase(), .{ .old = tree, .new = second }, .{});
defer changes.deinit();
std.debug.assert(changes.items.len == 1);
std.debug.assert(changes.items[0].status == .modified);
std.debug.assert(std.mem.eql(u8, changes.items[0].path(), "src/main.zig"));

// And as the patch git prints, when text is what you want.
var patch: std.Io.Writer.Allocating = .init(gpa);
defer patch.deinit();
try relic.diff.unified(gpa, io, &patch.writer, .{ .db = repo.objectDatabase(), .changes = changes.items[0..1] }, .{});
std.debug.assert(std.mem.startsWith(u8, patch.written(), "diff --git a/src/main.zig b/src/main.zig\n"));

// Put the first tree back, in place of what is staged: files the tree
// lacks go, changed ones are rewritten, and untracked and ignored files are
// left alone. `.{ .switch_from = head_tree }` keeps what is staged, as a
// switch to another branch does. With no ignore rules, an ignored file in
// the way is refused like any other.
var careful = rules;
careful.ignore = null;
const restored = try relic.worktree.engine.checkout(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase(), .tree = tree, .mode = .replace_staged }, .{ .rules = careful, .programs = null });
std.debug.assert(restored.written == 1);

// A blob of any length is read as it is stored, as `git cat-file`
// reads one: `stream` inflates it as it is read, where `read` holds an
// object whole and refuses one past `max_object_bytes`.
const blob = try repo.objectDatabase().stream(io, changes.items[0].new.?.oid);
defer blob.close(io);
var copy: std.Io.Writer.Allocating = .init(gpa);
defer copy.deinit();
_ = try blob.reader().streamRemaining(&copy.writer);
std.debug.assert(std.mem.eql(u8, copy.written(), "pub fn main() void {\n    work();\n}\n"));
```
<!-- END GENERATED -->

### After a power cut

**By default an index, a ref or an autostash can name an object that is gone.**
Loose objects are not synced unless `core.fsync` says so, in git as in relic;
on Windows both sync them unless `core.fsyncObjectFiles` is `false`.
With `core.fsync=added` or `all` each object's bytes are synced before its name
appears, and the names before an index, a ref, `FETCH_HEAD`, an autostash or
fast-import's marks that name the object are written. A loose object a write
finds there already counts as written. `Odb.syncBatch` does the same for a name you
keep yourself; closing the database does not.

With `core.fsync` unset relic syncs packs, their indexes, the commit-graph, the
index and the refs; git leaves out the last two. After a power cut a ref, `HEAD`
and the index are each whole, the old one or the new one. Once the operation
that wrote them has returned:

| | After a power cut |
|---|---|
| A ref or `HEAD` in reftable | the new value |
| A loose ref, `HEAD` as a file, an index entry | may be the old one if written last: the bytes are synced, the name is not, and git syncs no names |
| A received pack | there; the ref that names it is as above |
| An autostash | its file or its ref there; its objects as said above |

Where a finished update must outlast a power cut, keep the refs in reftable.
`error.PublishedNotDurable` says that the refs of a reftable have moved and
that the directory could not be synced after it: the operation is done, and
whether it outlasts a power cut is not known. A command of several steps, such
as a merge, a fetch or a branch's deletion, returns it last, with every step
done. A push served here is answered `ok`, with a warning.

A repository just made by `Repository.create` is not durable yet, in either
format: after a power cut it may be gone or incomplete, as after git's `init`.
Of what it writes only the bytes of `HEAD` and the name of `objects/pack` are
synced. The table holds once the caller has synced the repository's files, its
directories and the directory it is in.

This holds under `core.fsyncMethod=fsync`, the default here, and `batch`.
`core.fsync=none` and `core.fsyncMethod=writeout-only` promise none of it.

### Snapshots

Checkout's `durability = .durable` syncs the selected file bytes, including
files whose writes were skipped, then their directories before success.
The default is `.none`. A snapshot store syncs nothing unless it is opened with
`.durability = .durable`, whatever `odb.fsync` is: then it makes its entire owned
tree/blob closure durable before returning an ID and uses durable checkout for
restore. `Odb.makeDurable(io, roots)` gives other callers the same barrier for
selected objects, including commit history and tag targets. Record an intent only after that barrier succeeds, and record
restoration only after durable checkout succeeds. A barrier failure is returned.

Durable completion reads the object closure and opens and syncs each loose
object or used pack/index and each affected directory. It waits on storage;
on macOS it also requests drive-cache flushes. Directory barriers are requested
on Windows through writable directory handles; a filesystem that refuses them
returns an error. The caller owns durability of the supplied root directory's
entry in its parent. Gitlinks and LFS payloads belong to separate stores.

`Odb.openAt` borrows its directory handle on success and failure; close
that original handle in the caller. Odb owns its format, sources and storage
policy together. Use `objectFormat()`, `settings()` and `allocator()` to
read them; changing format or storage policy requires a new database.
Repository configuration is borrowed through `configuration()`, and
changed through the repository. `writeConfig(io, .local, edits, .{ .diagnostics = d })`
writes `.git/config` (`.worktree` the worktree's `config.worktree`, or the
shared file while `extensions.worktreeConfig` is off): the file is read again
under its lock and only those edits applied, so another process's `git
config` since open stays; the configuration it would leave is checked whole
before it lands, and then published. `prepareConfig` takes edits worked out from
what `configuration()` says: `error.ConfigChanged` where the file says something
else by then, and otherwise a write that holds the file's lock until its
`commit` or `deinit`. `editConfig(io, values, .{ .diagnostics = d })`
sets values in memory only, over every file as later `-c` values are, kept
through `refreshConfig` and every write and never written; the repository's
format (`core.repositoryFormatVersion`, `extensions.*`) is refused there.
A change of hash or ref backend requires reopening.

`worktree.snapshot.Store` records a working tree in a private object store.
A snapshot is a tree ID. Before returning it, capture takes every tree and
blob it reaches into the store, including unchanged objects held only by
the source. Reads and reopening use only the private objects, never the
source's packs or alternate metadata. A rewrite and prune in the source
cannot make a snapshot unreadable.
Objects already owned are not copied again; a bounded cache skips subtrees
whose closure has been completed. Reopening rebuilds that cache as needed.

<!-- BEGIN GENERATED zig build docs -- snapshots -->
```zig
const snapshots = relic.worktree.snapshot;
var store = try snapshots.Store.open(gpa, io, private_dir, .{
    .kind = repo.objectFormat(),
});
defer store.deinit(io);
const first = (try store.capture(io, .{ .repository = repo }, .{ .programs = null })).snapshot;
const second = (try store.capture(io, .{ .repository = repo }, .{ .programs = null })).snapshot;
var changes = try store.diff(io, first, second, .{});
defer changes.deinit();
_ = try store.restore(io, first, destination_dir, .{
    .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null },
});
```
<!-- END GENERATED -->

The source index supplies tracked paths, including ignored ones. Capture
reads their working files and untracked-not-ignored files under the source's
ignore, attribute, line-ending and filter rules, without writing its index,
refs or objects. Present files are read afresh each time; sparse tracked
paths absent by policy keep their indexed contents. Configured filter programs
need `CaptureOptions.programs`, and `null` passes over those that are not
required; native LFS writes into the private store even
when the source has its own `lfs.storage`. For a folder without a repository,
pass `.{ .folder = .of(folder_dir) }`: its `.gitignore` and `.gitattributes` apply,
and no configuration is read from outside it.

Like jj's working-copy snapshots, capture includes new files automatically
and returns the same tree for unchanged contents. Like `git stash create`,
it leaves the working tree alone and returns an object name. The result
needs only its tree closure, with no history parents, stash stack or index
snapshot. Gitlinks record submodule commits rather than their files. LFS
pointers are Git blobs; referenced LFS payloads are outside the Git object
closure, and restoring emits pointers unless filter drivers are supplied.

Restore writes an empty destination by default and refuses files in the
way. `RestoreOptions.from` names its previous snapshot so removed paths can
be deleted; `RestoreOptions.force` allows discarding local changes. Tree attributes
apply on restore, and `checkout.rules` supplies additional core settings and
filter drivers. Paths outside the previous and new snapshots are left alone.

The caller serializes operations, retains tree IDs, and decides sequence
numbers, frames and retention. The store writes no refs. Objects needed by
retained IDs must be kept; close the store before collecting its objects
and reopen it afterwards. To migrate existing borrowed tree IDs, call
`store.adoptTree(io, &source_db, tree)` while their old objects still exist.
It copies the same tree and blob closure without recapturing files, including
objects split between the source and store, and applies the store’s durability
policy before returning the unchanged ID. A failed capture returns no snapshot, and any
objects already written remain reusable. Set the object database's sync
options when retained IDs need durable objects before they are published.

## Design

Every function that allocates takes the allocator as its first argument and every function that
touches the disk or the network takes a `std.Io`. Concurrent work — reading
objects and deflating entries while a pack is written
(`PackOptions.threads`, one task per processor unless asked otherwise),
resolving a received pack's deltas — goes to the caller's executor, never to
threads of the package's own. A
process starts only through a `repo.program.Programs` the caller hands in; without
one, a hook is not run and a setting that would run a program is a named
refusal. An operation that reads or writes a repository's files takes it in
`grants`, a `repo.Grants`, with the hooks to run and the filters the files go
through; no field of it has a default, and `.none` runs nothing. Relic prepares git commands, scrubs the supplied environment and
keeps the caller's launcher and execution policy; conduit spawns, feeds,
collects, waits and kills. `program.run` applies one deadline to input, output,
waiting and cleanup, and refuses unavailable concurrency. Clocks are read
for program deadlines, and uplink reads them for certificates and timeouts.
Everything else that needs the time takes it from the caller, with the identity. One word outlives a call without a caller holding
it, and it is the answer to which SHA-1 instructions this processor has,
asked once.

**A call waits as long as git would, and a cancel ends it.** Smart HTTP, ssh, a
hook, a filter and a credential helper have no deadline, as in git: only
`http.lowSpeedLimit` with `http.lowSpeedTime`, and git-lfs's timeouts for its
own requests, end one that stands still. To limit a call, run it on a task
(`io.concurrent`) and cancel that task: the connection is closed, a program
the call started is killed (or ended as the `SpawnHook` it was given says),
and the call returns `error.Canceled` unless its work was already done. What
such a program itself left running goes on.

**What is written is what git reads.** The index's bytes, a tree's entry
order, a commit's header order, a ref file's trailing newline,
`packed-refs`' header space. The suite proves it in both directions: an index
git wrote is read and written back byte for byte, and a tree this writes is
the tree `git write-tree` writes over the same files. One stated exception is
that a loose object's *compressed* bytes need not match git's — an object's
name is the hash of its uncompressed content and git never compares the
compressed form. Objects are deflated at level 1, which is what
`core.looseCompression` defaults to.

**Line endings decide a blob's name.** `text`, `text=auto`, `eol` and
`core.autocrlf` decide whether a blob is stored with its carriage returns
removed, and therefore decide its name and the name of every tree above it.
Two different rules call a file binary and both are here: a NUL in the first
8000 bytes decides whether a *diff* is printed, and a lone carriage return, a
NUL, or more than one non-printable byte per 128 printable ones decides
whether a file is *normalised on check-in*. The second is the one conversion
asks. A `filter` runs the program its configuration names, through the
caller's `Programs`; without them, a required filter is a named refusal
carrying its name. `working-tree-encoding` converts UTF-16 and UTF-32 files
to UTF-8 on the way in and back on the way out, with git's byte order mark
rules; another character set is refused by name.

**Every replacement goes through the file git would lock.**
`O_CREAT|O_EXCL` on `<file>.lock`, write, make durable, rename. No advisory
lock is taken, because git takes none and a lock that is not git's lock does
not stop it, and a reader never blocks: it sees either the whole old file or
the whole new one. A file that is a symbolic link is locked and written where
it leads, as git does it; a ref is replaced itself. A lock another writer holds
is `error.LockHeld` and is left exactly where it was found. `repo.fs.staleReport`
says whether it is held, which process id is in `<file>~pid.lock`, and whether
that process still exists — process ids are reused, so that is a report for a
person and not permission to remove anything. `repo.fs.OnContention` chooses
between failing at once and waiting with git's own backoff.

**A lookup narrows before it searches.** A repository with many packs has one
binary search per pack on every lookup unless something narrows it, and
`pack/multi-pack-index` is what git writes to narrow it. It is read at open
and consulted first: it says which pack holds the object, and that pack's own
index is still what gives the offset. Doing it the other way round would turn
a stale index into a read at a wrong offset rather than a miss. An index that
does not parse, or that names a pack this database has not opened, is a miss
and the packs are asked in turn; `Odb.stats` counts both, so a caller can see
which happened. On a miss the object database re-scans the pack directory once
and tries again, because a `git gc` may have packed the object away between
the two.

**Durability is a policy with four values, and airlock does the syncing.**
`repo.fs.Sync.none` syncs nothing, which is what a loose object gets when
`core.fsync` is unset, except on Windows. `ordered` orders a file's bytes before
its name appears and promises no more. `batch` orders each file's
bytes before its name appears and leaves the end of the batch to make them
durable: `Odb.syncBatch` flushes the directories loose objects were written to
or found in, once each, and `objects` above them, and a written pack flushes its
directory. `per_file` makes each file
durable before its name appears, as git does with `core.fsync`; a lock's
directory is flushed too when it is asked to (`LockFile.Options.sync_directory`).
A lock's own descriptor is synced before the rename in the last three, which is
the step that prevents an empty ref or a truncated index. Every sync, rename and
replacement goes through
[airlock](https://github.com/pedronaugusto/airlock), which says what the
filesystem reached and refuses a level it cannot keep; on macOS `F_FULLFSYNC` is
the real barrier, since `fsync(2)` reaches the device and not the drive's own
cache.

**Every path from a tree is checked before it is written.** A tree entry's
name is written by whoever wrote the tree and becomes a filesystem path on
checkout. Refused everywhere: `.` and `..`; `.git` in any case and in every
spelling NTFS or HFS+ opens as it, `git~1` and `.git::$DATA` among them; a
link named `.gitmodules`; an entry standing where another entry of the tree
has its directory; and any write, removal or new directory past a symbolic
link on the disk. Refused on Windows, as git refuses them there: DOS device
names such as `aux.c`, a component ending in a dot or a space, a colon, a
backslash inside a name and a drive letter; elsewhere these are names like
any other, and the Linux kernel's tree checks out. A ref name ending in
`.lock` is refused too, since that is the name of the file that blocks every
update to the ref without it.

**A remote that works from the person's terminal works from here.** relic
reads the configuration their git reads — the system file their git was built
with, the XDG file, `~/.gitconfig`, the `GIT_CONFIG_*` variables — runs their
`ssh` with their `~/.ssh/config`, and asks their credential helpers, the ones
`gh`, the keychain or a credential manager installed, byte for byte as git
asks them. It stores no secret of its own and asks the person nothing unless
the caller passes a prompt. When a remote refuses, the caller gets values
rather than a sentence — which helpers were asked and what they said, what
the server or ssh said — so it can tell the person what to fix.

`transport.url.Url.parse` gives the scheme, user, host, port and path as
slices of the supplied text. Bracketed IPv6 and ports work in scp syntax as
well as `ssh://`; an at-sign in a repository path stays in the path.
`file://` and local paths name local repositories. `<helper>::<address>`,
a `<scheme>://` URL for a scheme relic does not speak and `remote.<name>.vcs`
name a remote helper: `Url.parse` refuses them as `UnsupportedTransport`,
`url.helperOf` names the helper, and a `Session` runs `git-remote-<name>`
from `PATH` as git runs it, `protocol.<name>.allow` deciding whether it may.
Callers decide which schemes and default ports name the same remote; they do
not need to split the URL themselves.
`transport.url.Identity.parse(gpa, text)` owns the raw text and decoded
SSH/file URL fields under `identity.url`; release them with `deinit`.
Decoding precedes splitting, including home paths and encoded delimiters.
Scp shorthand and plain paths keep percent signs literal, HTTP keeps its
encoded request path, and `identity.url.raw` always retains the original.

**`git://` is reached as git reaches it.** The program `GIT_PROXY_COMMAND`
names, else the first `core.gitProxy` that matches the host and port as
written (` for <domain>` at a dot boundary, `none` for none), is run with the
host and the port and carries the conversation. Without one, a TCP connection
goes to the port, 9418 unless the URL names another, through uplink's dialer.
The request is git daemon's, with protocol v2 for upload-pack alone and
`GIT_OVERRIDE_VIRTUAL_HOST` as the host when it is set; a daemon that refuses
is `RemoteError`, with its `ERR` words. The TCP connection is the network's
(`Means.network`); without one only a proxied `git://` works.

**HTTP and TLS are [uplink](https://github.com/pedronaugusto/uplink)'s.** relic reads git's
`http.*` settings, its environment and git-lfs's own settings, and hands
uplink what they say: the authorities trusted (`http.sslCAInfo` in place
of the system's, `http.sslCAPath` besides them), whether a server is checked
at all, the client certificate and the passphrase its helpers give, the
proxy with the answer curl or Go would give it, and git-lfs's timeouts.
uplink keeps connections, goes through proxies with TLS to the server inside
the tunnel, and answers client-certificate requests, which the standard
library's client cannot. The `relic` module names no uplink type;
`relic_net.http_backend` and `relic_lfs.server`, which serve on uplink's
server, hand out its handler.

**Warp decodes loose objects, packs and binary patches.** Its decoder checks the zlib
checksum, decodes into caller-owned output, and leaves the following stream in
the input reader. Large received entries use its bounded streaming reader.
Checksums are verified before object content is returned.

HTTP(S) remotes and LFS accept `socks4://`, `socks4a://`, `socks5://` and
`socks5h://` proxies, with port 1080 when none is given. SOCKS4 and SOCKS5
resolve the origin locally; SOCKS4a and SOCKS5h send its name to the proxy.
A URL's `user:password@` supplies SOCKS5 authentication, or the userid for
SOCKS4. HTTPS starts TLS to the origin inside the SOCKS tunnel. A named
remote's `remote.<name>.proxy` overrides `http.proxy`; `no_proxy` still applies.
A fetch, clone or push given a `proxy` (`transport.Proxy`) goes through that
one, or none, whatever these say.

**A merge is git's merge-ort.** Renames, directory renames, directory/file and
type conflicts, submodules and criss-cross histories resolve as git resolves
them, with git's conflict messages, and a stopped merge, cherry-pick or rebase
leaves git's state files, so either tool continues the other's. Thousands of
random histories are merged by both and compared tree, stages and messages;
where git's own merge-ort stops on an assertion, relic stops with a named
error at the same place.

**LFS needs no git-lfs.** Pointers are cleaned on add and smudged on checkout
in process; the server is found where git-lfs looks for it and asked the way
git-lfs asks it, over https or git-lfs's pure-ssh protocol; the last lock
listing is kept where git-lfs keeps it, in its JSON, so either tool shows the
other's locks offline. A repository carrying git-lfs's own hooks works on a
machine without git-lfs. The other side is here too: `relic_lfs.server` serves the
batch API and the locking API on uplink's server beside git's smart HTTP, the
objects in a store the caller gives (a directory, or S3-compatible storage the
client reaches through signed URLs) and every request put to the caller's
hook, and git-lfs pushes, clones, pulls and locks against it.

**What the other side says has a limit.** `max_message_bytes` bounds one message
before its pack: 1 GiB of a server's words, where a listing of a million refs
comes to about 100 MB, and 256 MiB of a client's, where a clone of them asks for
about 50 MB. Past it is `error.MessageTooLarge`. The pack has limits of its own,
`receive.maxInputSize` and `max_object_bytes`.

**The hash is the floor under a repository whose files have size.** Both
architectures carry SHA-1 instructions, and this package uses them: aarch64's
`sha1c`, `sha1p`, `sha1m`, `sha1h`, `sha1su0` and `sha1su1`, x86-64's
`sha1rnds4`, `sha1nexte`, `sha1msg1` and `sha1msg2`. Which arm runs is decided
by asking the processor and not by what the compiler was told, so a binary
built for a baseline target — which is what anything distributed is built for
— uses the instructions on a machine that has them. The target does not take
that choice away either: the aarch64 assembly asks for the extension itself
and the x86-64 assembler does not gate these. One thing does take it away.
Both arms are assembly, and the self-hosted x86-64 code generator has no
encoding for these instructions, so a build that uses it — a Debug x86-64
build, in practice — takes the software rounds. The x86-64 arm is checked against the software rounds under emulation,
on every length to eight kilobytes.

Performance measurements live in the `bench` branch harness and run on a
quiet machine. The unit suite counts objects written, fan-out directories,
hashed files, cache-tree work, packed reads and bytes; it compares hashes,
staged trees and pack sizes without clock ratios or speed limits.

An entry whose recorded stat still matches is neither opened nor hashed, and
a valid cache-tree node is used as it stands. A staging pass can put its new
blobs into one pack instead of separate loose objects. Another reader sees
that pack only after the pass finishes; `Odb.repack` can deltify it afterwards.

**A pack is written in git's order, and nothing is taken away until it is
there.** `odb.pack.Writer` streams the entries into a temporary and writes the
index beside it; what is held is one object, the deflate state, and one index
entry per object. `Odb.writePack` is the policy on top: the objects are
ordered by type descending, then by git's own hash of the tail of the path
they were found at, descending, then by size descending, and each is tried
against a sliding window of the ones already written — ten of them, a chain no
deeper than fifty, and a delta kept only if it is at most half the object it
stands in for. `PackOptions.window_bytes` bounds that window by weight as well
as by count, so a few large objects cannot become the high-water mark, and an
object past `big_file_bytes` is written whole and never enters it.
Small delta bases use a 16 KiB hash table and matches compare whole words;
loose pack inputs are read through a 16 KiB buffer.
Starting an entry compressor copies its defined state, leaving token and chain
bytes to be filled before use instead of copying their unused storage.

The writing is spread over tasks of the caller's `std.Io` (`Io.Group.async`),
one per processor by default. They read the loose objects, inflate the whole
objects of packs and deflate the entries, batch by batch, into buffers the
calling task sized and allocated beforehand, so those allocate nothing. They
search for deltas too: the objects in pack order are cut into groups of at
least 512, each ending where the path hint changes, and an object is tried
only against the window of its own group. The groups depend on the objects
alone, so every task count, and every Io, writes the serial writer's bytes.
git cuts one segment per thread and moves the cuts as threads steal work, so
its deltas change with `pack.threads`; the groups here cost 0.04% of the pack
on a repack of ghostty against one window over everything. A searching task
allocates its delta indexes through the database's allocator one call at a
time, under a lock, so that allocator need not be thread-safe. The deltas
packs hold and the writing stay on the calling task, in pack order. While the
tasks search one batch, they read the next and deflate the one before.
Objects that come from packs are written as their packs store them, as git's
pack-objects reuses them (`PackOptions.reuse_packed`): a delta whose base is
written before it, with its chain of such deltas within `depth`, is copied
without being read, searched or deflated, and an object written whole is
copied rather than deflated again. Each copy is checked against the CRC its
pack's index gives, and an object a reused chain rests on is searched only for
deltas shallow enough to keep that chain within `depth`. Which deltas are
reused depends on the objects and their packs alone, so every task count
still writes the same pack.
`PackOptions.batch_bytes` bounds what the three batches hold ahead of the
writer. At most six tasks read loose files at once: beyond a few, opening
files contends in the kernel. An Io that cannot run a task in parallel runs it
inline, and `threads = 1` is the serial writer with no tasks at all.
`collectLoose` and `collectAll` read the headers and the loose trees on tasks
too, and hand the headers to `writePack`, which then reads every loose object
once and an object `collectAll` found in a pack from the pack.

The order the two files become visible in is not free to choose. A reader
finds a pack by its `.idx`, so the pack is renamed into place first and the
index second, which is git's order too. `Odb.packLoose` and `Odb.repack`
extend that to the objects they replace: the pack is written and made durable,
the index likewise, the database re-scans so it can read the new pack itself,
and only then are the loose files removed — and only the ones the new index is
asked about and confirms. At no point is an object in neither place, and a
reader that listed the packs before all this and looks for a loose object
after it finds the pack on its second look, because a miss re-scans once
before it is a miss.

Removing the packs a repack replaces is off by default: a pack a second
process has open can be removed on one platform and not on another, and
nothing here can tell whether one has. A repack of the same objects with the
same settings writes the same bytes, so it has the same checksum and the same
name — the new pack *is* the old one, and that is the one name the removal
pass skips.

**Packs are read with positional reads by default.**
A read is one 8 KiB block, aligned in the file, and each pack keeps up to
32 MiB of them, never more than its own size, each allocated when first read
(`Odb.Options.pack_read_cache_bytes`), block `b` only ever in slot `b`
modulo their count. A pack that fits is read at most once, whatever order its
objects are read in, as a map would read it. An entry of 64 KiB or more streams through a 64 KiB buffer
of its own instead. Where a read lands therefore depends only on what is
wanted, never on the reads before it, and a pass whose delta-base cache holds
at least what an earlier pass's held reads no more calls and no more bytes
than it did. I/O failures are still returned to the caller.
An inflate uses Warp's published temporary slack for its fast loop, then
returns an owned result of the exact checked size.
`Odb.Options.map_packs` asks for a memory map instead, which is faster on a
cold cache and costs two things: on macOS a pack replaced underneath a mapping
is a signal rather than an error value, and on Windows a live mapping stops
the `gc` that wants to replace the file.

**Collision detection is on, as git's is, and there are three things to know
about it.** A SHA-1 collision is public and buildable, so two different
objects can be made to carry one name.
`Odb.Options.detect_sha1_collisions`, which `Repository.open` and
`Repository.create` both forward, runs the check the counter-cryptanalysis
paper describes on every name taken, of an object written, received or
verified, loose or packed; `false` turns it off. The identical-prefix attacks all follow one of thirty-two
known disturbance vectors, and a block that could have come from such a pair
is recognisable from the block alone. Per block it is a few dozen masked
comparisons that reject nearly everything; a block that survives them has its
sibling message reconstructed and the compression function re-run from the
step the vector is anchored at. The method needs the expanded message and
the intermediate states, which the processor's SHA-1 instructions do not
hand back. It reports rather than
repairs: `error.CollisionAttack`, with nothing written, in place of a quietly
different name. And what it guards is git's object format rather than a file
on the disk — the published colliding documents are not colliding *objects*,
because `"blob <size>\0"` goes in front of the content and moves every block
of the message, so git stores both of them today under two names. The
disturbance-vector table and the bit conditions are transcribed from the
reference implementation, and the transcription is checked two ways: the
published colliding pair is detected, both halves, and no object in any
fixture repository is.

**Each public operation runs on an arena fed from the caller's allocator**, so
the peak is bounded by the operation and the free is one call. What outlives
an operation is held by the object database: the pack indexes, read whole at
open so a lookup costs no syscall; the multi-pack index, when there is one,
for the same reason; the delta base cache, keyed by pack offset and kept in
least-recently-used order under a byte budget named in `Odb.Options`; the
names of the loose objects in each directory a name was shortened against; the
commit-graph, once one was asked for, until its files change; the
blocks positional pack reads keep, up to 32 MiB or the pack's size for each
pack read, as they are read, under `Odb.Options.pack_read_cache_bytes`; one
deflate window, which is sixty-four kilobytes and is taken at `open` whether or
not anything is written; and, once a database has written anything, one
deflate state and one
output buffer, the state being two hundred and twenty-four kilobytes, because
a cold `addAll` writes one object per file. A database that is only read takes
neither of those two. Writing a pack adds
the delta window on top, which `PackOptions.window_bytes` bounds by weight as
well as by count, its per-base delta indexes, and one index entry per object — a name, an offset and a
CRC — which has to be sorted before it is written; written on several tasks,
three batches within `PackOptions.batch_bytes` and a deflate state for each
task, and a decoder and a read buffer for each when objects come from packs. There is no object cache; a returned slice's
doc comment says who owns it.

**The index is read and written at three versions.** Versions 2, 3 and
4 are read, and an index is written back in the version it has: a version 4
one stays 4, and 2 and 3 are each written as the other, 3 only when an entry
needs an extended flag. `WriteOptions.version` asks for another. `TREE`,
`REUC`, `UNTR` and `FSMN` are understood. Any other extension whose signature
begins with an upper-case letter is optional: it is read, kept in
`Index.unknown` for a caller to look at, and not written back, as git writes
back none it does not know. A lower-case one is mandatory and is either
understood or a named refusal, because quietly dissolving one loses entries.
`link` — the split index — is understood: both of its bitmaps are decoded and
the shared file is merged, so nothing is invisible, and it is written back
split, as git keeps it, over a `sharedindex` file that has to stay beside it;
`Index.dropSplit` makes the next write one complete index. `EOIE` and
`IEOT` are caches of byte offsets into the very file being rewritten, so what
is copied is nothing and what is kept is that they were there: the offsets are
taken again from the file being written. An index that carried them gets them
back, one that did not gets neither — which is what stock git writes, since it
writes them only when `index.threads` asks for a reader that can use them.
`WriteOptions` says so outright for a caller writing for a particular reader.
git's racy rule is implemented: an entry whose modification time is not older
than the index file's own is content-checked rather than trusted, and a
racily-clean entry's recorded size is written as zero so the mismatch survives
into the next index. How much of a modification time means anything is
measured rather than assumed — a file written into the directory, stat'd three
times, and the largest round unit every reported time is a multiple of is the
answer — because a filesystem that keeps whole seconds and one that keeps
nanoseconds need opposite answers here, and guessing either way is a bug.
`dev`, `uid` and `gid` come from the platform where it reports them — writing
zeros there is what makes the next `git status` treat every entry as needing a
refresh and re-hash the whole working tree.

Reachability bitmaps are opened on first use, beside the indexes held already,
and kept while the packs they were found beside are the ones there.
`rev_walk.object.walk.missing` uses their wanted-minus-hidden object set for unfiltered,
non-shallow requests, including upload-pack's enumeration; their name hashes
remain delta hints. `rev_walk.count` intersects that set with the commit type
map. `Odb.stats.bitmap_hits` records the requests answered this way.
`Odb.Options.use_bitmaps = false` makes the same requests walk objects instead.
A commit outside the selected bitmap entries, a filter or a shallow boundary
uses the ordinary walk. Pack bitmap writing requires a closed DAG and refuses
`BitmapNotClosed`; commit-graph writing refuses shallow input and cycles.

## API

The root is one module per concern, and each of those holds the modules
that belong to it: `relic.refs` is refs, their transactions and the log git
writes beside them, and `relic.refs.reftable.table` is the table format.

<!-- BEGIN MODULES -->
| Module | Purpose |
|---|---|
| `repo` | `Repository.open`, `create` (templates and `--shared` included), `templateDir`, `openIndex`, `head`, `headTree`, `writeCommit`, `writeTag`, `beginRefs`, `configuration`, `writeConfig`, `prepareConfig`, `editConfig`, `refreshConfig`, `loadWorktree`, `loadIgnore`, `loadAttrs`, `listWorktrees`, `pruneWorktrees`. The front door. |
| `repo.warning` | What git would print as a warning, as a value. |
| `repo.hooks` | git's hooks with git's arguments, environment and input. |
| `repo.program` | `Programs`, `SpawnHook`, `Invocation`, `run` — the one place a process starts. `Programs.spawn` supplies creation and termination using conduit children. |
| `repo.fs` | `Sync`, `OnContention`, `staleReport`, `Resolution`, `Shared`, `ownedByCurrentUser` — the lock, durability and timestamp policies every writer and every stat comparison here goes through. |
| `repo.safe` | `Ownership`, `directoryIsSafe`, `bareRepositories` — `safe.directory` and `safe.bareRepository` as git applies them to a repository it discovers: another user's repository opens only where the system, global or command-line settings name it, and a bare one is not discovered under `explicit`. |
| `repo.ident` | `signature` — who an author or committer is, as git's `ident.c` decides: `GIT_AUTHOR_*` and `GIT_COMMITTER_*`, `author.*`, `committer.*`, `user.*`, `EMAIL`, then what the caller says the machine has; under `user.useConfigOnly` a name or email the configuration does not give is refused by name. |
| `repo.state` | The state files an operation keeps in the git directory: written, read and removed in one place. |
| `repo.rev_parse` | `resolve`, git's revision grammar, `@{<date>}` with git's approximate dates included, read against the clock the caller gives; `resolveMergeBase`, that or the merge base `a...b` names, as a branch's start is read; `range`, `git rev-list`'s arguments (`v1..main`, `a...b`, `^a`, `a^@`, `a^!`, `a^-`), for `rev_walk.Walk.add`. |
| `repo.date` | `Context`, `Expiry`, `parseExpiry`, `approximate`, `Mode`, `Clock`, `LocalZone`, `show` — the time and zone a date is read against, git's approximate dates and expiries, and git's `--date=` modes. |
| `repo.pathspec` | `parse`, `Pathspec` with `matches` and `how`, `Flags`, `How`, `Reader` — which paths a command is about, as git reads a pathspec: prefixes, globs and git's magic (`:(top)`, `:(exclude)`, `:(icase)`, `:(literal)`, `:(glob)`, `:(attr:…)`, which `Repository.parsePathspec` gives the attributes to ask), for `worktree.engine.AddOptions.paths`, `diff.TreeOptions.paths` and `rev_walk.Walk`. |
| `hash` | `Kind` (`sha1`, `sha256`), `Oid`, `Hasher` with `Options` and `nameObject`. The hash is a parameter from the first line, not a width bolted on later. |
| `hash.sha1` | SHA-1 over the processor's own instructions, with the eighty rounds as the fallback and the choice made at run time. |
| `hash.sha1dc` | SHA-1 that checks each block for the signature of a collision. A database asks for it unless `Odb.Options.detect_sha1_collisions` is false; a bare `Hasher` does not. |
| `object` | `Type`, `Mode`, `Tree` and `Tree.Builder`, `Commit`, `Tag`, `Signature`, `ExtraHeader`. Parsing and writing, with git's tree sort rule and header order. |
| `object.fsck` | What git's `fsck` finds wrong with an object's bytes, every message id at git's level: `Rules` from `fsck.*`, `fetch.fsck.*` and `receive.fsck.*` with skip lists, `forTransfer` for `transfer.fsckObjects` and `fetch.fsckObjects`, and the `.gitmodules` and `.gitattributes` a tree names (`checkBlob`). |
| `odb` | `Odb.open`, `read`, `readInto`, `readHeader`, `peelTo`, `treeEntry`, `exists`, `existsOwn`, `own`, `findPrefix`, `listPrefix`, `write`, `writeStream`, `listObjects`, `listAlternates`, `addAlternate`, `removeAlternate`, `removeAlternates`, `verify`, `refresh`, `syncBatch`, `placement`, and the `stats` counters. Loose objects, the packs, `objects/info/alternates` and the multi-pack index. Writing packs: `collectReachable`, `collectLoose`, `collectAll`, `writePack`, `packLoose`, `repack`, and `beginPack` / `writeInto` / `finishPack` for a caller filling one as it goes. Objects kept in memory: `holdWrites`, then `writeHeld` or `dropHeld`. |
| `odb.abbrev` | Short object names as git prints them. |
| `odb.bitmap` | Pack and multi-pack reachability bitmap files, and git's EWAH/XOR encoding. |
| `odb.commit_graph` | The commit-graph, read and encoded as an accelerator. |
| `odb.commit_graph.bloom` | Git's changed-path Bloom hashes. |
| `odb.rev_index` | A pack's reverse index, `pack-<name>.rev`: its objects in the order they sit in the pack, each named by its position in the `.idx`. |
| `odb.mtimes` | A cruft pack's object times, `pack-<name>.mtimes`: when each object it holds was last written or wanted, which `prune` and `repack --cruft` date that object by instead of by the pack's own time. |
| `odb.islands` | Delta islands, the pack writer's side: which islands each object is in, and whether one may be a delta of another. |
| `odb.index_pack` | Receiving a pack: what `git index-pack --stdin --fix-thin` does. |
| `odb.pack` | Packfiles, and the `.idx` beside them. |
| `odb.delta` | The delta encoding a packfile uses. |
| `odb.midx` | The multi-pack index, read and encoded as an accelerator. |
| `odb.quarantine` | `Quarantine` — objects held apart until accepted, git's `tmp_objdir`: begun, read through, migrated or discarded. |
| `odb.tree_editor` | `Editor`: a tree changed by paths without an index, reading and writing only the trees they go through. |
| `refs` | `Store`, `Ref`, `Resolved`, `Transaction`, `Expected`, `packed-refs` read and write. `Store.root` and `Store.special` own the root refs (`ORIG_HEAD`, `CHERRY_PICK_HEAD`, ...) and the special refs (`FETCH_HEAD`, `MERGE_HEAD`) in either ref format; `deleteRefs` removes refs by any safe name; `writeInitial` writes a new repository's first refs and `writeInitialLogs` a new store's logs; `list` keeps what is no ref apart in `broken`; `main-worktree/` and `worktrees/<id>/` read another worktree's refs; `create` lays down a new ref store. Logs in either format through the store: `readLog` (`Log.at` for `HEAD@{n}`), `logExists`, `appendLog` under a `LogPolicy` (`core.logAllRefUpdates`), `createLog`, `expireLog` (git's `reflog expire` and `reflog delete`, `--rewrite` and `--updateref`), `deleteLog`. |
| `refs.reftable` | Reftable: the table format, and the stack of tables `tables.list` names, which is the ref store. |
| `refs.reftable.table` | The reftable format: one table read and written. |
| `refs.reftable.stack` | The stack of tables `tables.list` names: the ref store. |
| `refs.verify` | git's `refs verify`: what is wrong with the refs themselves, by `fsck.<msg-id>`. |
| `refs.names` | What a ref may be named: `checkFormat` (git's `check_refname_format`, with its one-level and pattern flags), `isSafe` (what a deletion may name), the root, special and per-worktree classes, `parseWorktreeRef` for `main-worktree/` and `worktrees/<id>/`, and every root ref by name (`Root`, `Special`). |
| `config` | `Config.open`, `get`, `all`, `getBool`, `getInt`, `getPath`, `subsections`, `origin`, `set`, `unset`, `renderWritable`. Lossless: setting a value rewrites one line; a repository's files are written through `Repository.writeConfig`. `include.path` and `includeIf` with `gitdir:`, `gitdir/i:`, `onbranch:` and `hasconfig:remote.*.url:`. |
| `config.user` | Where the person's git reads its configuration from. |
| `config.color` | `parse`, `When`, `wanted`, `readSlots` — git's colours: a value as `color_parse` writes it, `color.ui` beneath each writer's `color.<writer>`, and its `color.<writer>.<slot>` colours. |
| `index` | `Index.read` / `write` / `toBytes`, `Entry`, `CacheTree`, `ResolveUndo`, `RawExtension`. Versions 2, 3 and 4. |
| `index.sparse` | The sparse index. |
| `index.untracked` | The untracked cache, git's `UNTR`: read, kept true as entries come and go, and written. |
| `worktree` | The working tree: the engine, and what it is made of. |
| `worktree.engine` | `addAll`, `writeTree`, `checkout`, `resetIndex`, `status`, `list`, `applySparse`: over a directory, an index and an object database, under the `Rules` a repository gives. |
| `worktree.sparse_checkout` | `git sparse-checkout` as an operation: `set`, `add`, `reapply`, `disable`, `init` and `list`. |
| `worktree.linked` | `list`, `add`, `remove`, `prune`, `lock`, `unlock`, `move`, `repair`, each worktree's refs in the repository's ref format. |
| `worktree.blame` | `file` — `diff.blame` of the working file as it stands, a merge in progress included. |
| `worktree.partial` | `read`, `stage`, `unstage`, `discard`: hunks and lines of one file's change taken as `git add -p`, `git reset -p` and `git checkout -p` take them, refused where the index or the file is not what was read. |
| `worktree.snapshot` | `Store`, `capture`, `adoptTree`, `restore`, `diff`: working trees whose complete Git object closure belongs to a private store. |
| `worktree.renames` | `find`, `configured`: the renames `git status` finds among the staged changes, through diff's rename detection, and what `status.renames` asks for. |
| `worktree.remove` | `git rm`: the index entries a pathspec names removed, and their files and submodules, after git's check for what the removal would lose. |
| `worktree.move` | `git mv`: files, directories and submodules renamed in the working tree and the index together, after git's checks of every source. |
| `worktree.sparse` | Sparse checkout: which tracked paths belong in the working tree. |
| `worktree.ignore` | sweep's ignore stacks (`Stack`, `Checker`) for a working tree: `init`, `loadGlobal`, `addDirectory`; then the stack's `addText` / `mark` / `popTo` / `match` / `matchPath`, with the line that decided. |
| `worktree.attributes` | `Attrs`, `Attributes`, `unsupported`, `toGit`, `toWorktree`, `isBinaryForDiff`, `isBinaryForCheckIn`. |
| `worktree.convert` | What happens to a file's bytes between the working tree and the object database, in git's order. |
| `worktree.encoding` | Character sets, converted as git converts them through iconv: one place for both of git's jobs. |
| `worktree.fsmonitor` | `refresh`, `configured`, `ChangeSource`: the file monitor git asks through `core.fsmonitor` (its hook, protocol 1 and 2, or its own daemon, `true`, over the daemon's socket or pipe), or a program's own, deciding which files `status` looks at; `FSMN` read and written. |
| `worktree.filter` | Clean and smudge filters: the programs a `filter` attribute names. |
| `worktree.filter.native` | Native content-filter protocol. |
| `worktree.dir_scan` | `Scan` — a directory's entries with their stats, from `getattrlistbulk(2)` where the volume has it and a read and a stat per name where it does not. |
| `worktree.safe_path` | What a path from a tree is allowed to be. |
| `diff` | `tree`, `numstat`, `blobNumStat`, `unified`, `unifiedBody`, `isBinary`, `Colors`, `WhitespaceRule`, `IgnoredLines` — a file's patch as `git diff` and `git format-patch` write it (git's headers, unique abbreviations, `--binary`, `--full-index`, `--relative`), in colour as `git diff --color` writes it where `Options.colors` is given: `color.diff.<slot>`, whitespace errors by `core.whitespace`, the `whitespace` attribute and `diff.wsErrorHighlight`. |
| `diff.blame` | `file`, `reverse` — which commit each line of a file comes from, as `git blame` says, following renames: of a commit's version or of a text no commit has, the whole file or some of its lines, back to the first commit or to the ones given, through lines moved or copied where asked; in reverse, the last commit that has each line. |
| `diff.check` | `files`, `Report` — `git diff --check`: conflict markers, whitespace errors and blank lines at the end that a change brings in, as values and as git writes them. |
| `diff.combined` | `paths`, `write` — the combined diff of a merge against all its parents at once, as `git diff-tree -c` and `--cc` and `git show` write it. |
| `diff.driver` | `Drivers` — the diff driver each side of a diff takes by its `diff` attribute and mode, and what the driver says: binary or not, its `textconv`, the lines that start its functions. |
| `diff.external` | `External` — an external diff program (`diff.external`, a driver's `command`) run for a file pair in place of its patch, as `git diff` runs it. |
| `diff.hunks` | `FileDiff`, `Hunk`, `Line`, `Chosen`: a file's diff as values, and the text a choice of its lines makes, for a view that stages or takes back hunks and single lines. |
| `diff.line_range` | `parse`, `LineRange` — the lines `-L` names, by number, by expression or by function, as `git blame` and `git log` read them. |
| `diff.patch_id` | Patch ids: a name for what a commit changes. |
| `diff.pickaxe` | `Pickaxe`, `StatusFilter` — the changes of a diff that `-S`, `-G` and `--find-object` find, with `--pickaxe-regex`, `--pickaxe-all`, `-i` and `--text`, and the ones `--diff-filter` keeps. |
| `diff.rename` | Pairing deleted paths with added ones: git's `diffcore-rename`, for `git diff -M` and `-C` and for the merge. |
| `diff.similarity` | How much of one blob another is made of, scored exactly as git's rename detection scores it. |
| `diff.stat` | `files`, `write`, `writeSummary`, `Widths.configured` — `--stat` and `--summary` as git writes them, the widths from `diff.statNameWidth` and `diff.statGraphWidth`. |
| `diff.textconv` | `Textconv` — a file's text as its diff driver's `textconv` program writes it, for diff, blame, grep and range-diff; a cache for `cachetextconv`. |
| `rev_walk` | `Walk`, `Walk.count`, `Walk.add` of a `Range`, `mergeBase`, `mergeBases`, `mergeBasesMany`, `mergeBasesOctopus`, `independent`, `isAncestor`, `aheadBehind`, `parentsOf` — git's date queue and topological order, commit-graph generation numbers, the shallow boundary, and history simplified by paths (`Walk.paths`) as git simplifies it by default, with `--full-history` or with `--simplify-merges` (`Walk.history`); `min_parents` and `max_parents` for `--merges` and `--no-merges`. |
| `rev_walk.bisect` | `start`, `mark`, `nextStep`, `reset`, `log`, `replay`, `run`, `terms`: `git bisect` as git 2.56 does it, with its state files, its choice of commit, skips, `--first-parent`, `--no-checkout`, `--reset-when-found`, terms and pathspecs. A start that cannot go to its first commit is taken back, unless a `reference-transaction` hook refuses it, as in git; where a cancel ends that, the rest goes without telling the hook. |
| `rev_walk.cherry` | `cherry`, `same`: `git cherry`, and the commits of `<a>...<b>` whose change both sides make, as `--cherry-pick` and `--cherry-mark` tell them. |
| `rev_walk.describe` | `describe`, `head`, `Describer`: `git describe` with `--tags`, `--all`, `--long`, `--abbrev`, `--candidates`, `--match`, `--exclude`, `--first-parent`, `--always`, `--dirty`, `--broken`, a blob as `<commit>:<path>`, and `--contains` as `git name-rev` names it. |
| `rev_walk.fork_point` | `forkPoint` — `git merge-base --fork-point`: where a branch forked from a ref, through the ref's log. |
| `rev_walk.follow` | `follow` — `git log --follow -- <path>`: the commits that changed a file, followed back through its renames as git follows them. |
| `rev_walk.last_modified` | `lastModified` — `git last-modified`: for each path of a commit's tree, the commit that last changed it. |
| `rev_walk.line_log` | `LineLog` — `git log -L`: the commits that changed some lines of a file, or of several, the lines followed back as they moved and the files through their renames, each commit with its changes and the lines as it has them. |
| `rev_walk.path_walk` | `PathWalk` — git's path-walk: the objects a history reaches, in batches by the path that reaches them. |
| `rev_walk.mailmap` | `Mailmap.load`, `lookup`, `map`: `.mailmap`, `mailmap.blob` and `mailmap.file` read and matched as git reads and matches them. |
| `rev_walk.shallow` | A shallow repository's boundary: `.git/shallow`. |
| `rev_walk.object` | The object walk: every object a set of tips reaches past what is excluded, and the filters a partial clone asks it to apply. |
| `rev_walk.object.walk` | Which objects one side has that the other lacks, and whether a set of tips is whole. |
| `rev_walk.object.filter` | The objects a filtered pack holds, chosen as git's `list-objects` walk and its filters (`list-objects-filter.c`) choose them, so that a server sends what git's sends, object for object. |
| `merge` | `blobs`, git's `ll_merge` on parallax's three-way merge, and the stage-only tree merge. |
| `merge.rerere` | Recorded resolutions in git's `rr-cache`: `run`, `status`, `remaining`, `diff`, `forget`, `gc`. |
| `merge.three_way` | A merge of three trees carried into the index and the working tree. |
| `merge.subtree_shift` | Lining one tree up with another that holds it one or more directories down, or that it holds: git's match-trees, which the merge strategy options `subtree` and `subtree=<path>` run before a merge. |
| `merge.strategy` | Git's merge strategy options: the words `-X` hands the ort strategy, as `merge`, `cherry-pick`, `revert` and `rebase` take them and as they are kept between the steps of a sequence. |
| `merge.ort` | `trees`, `commits` — git's merge-ort: renames, directory renames, directory/file and type conflicts, submodules, virtual merge bases, git's messages. |
| `merge.octopus` | `commits` — git's octopus: several heads merged one after another, `read-tree --aggressive` then `merge-one-file`. |
| `commit` | Making a commit the way `git commit` does, its hooks in git's order. |
| `commit.notes` | `Notes`, `add`, `append`, `copy`, `remove`, `prune`, `show`, `merge`, `mergeCommit`, `mergeAbort`, `formatNote`: `refs/notes/*` read and written as `git notes` does, git's fanout and every merge strategy included. |
| `commit.todo` | The instruction sheet a cherry-pick sequence and a rebase work through: `.git/sequencer/todo` and `.git/rebase-merge/git-rebase-todo`. |
| `commit.branch` | `create`, `setUpstream`, `deleteMerged` — `git branch <name> <start>`, `--set-upstream-to` and `--delete-merged`: a branch made at a revision, tracking what `branch.autoSetupMerge` and `branch.autoSetupRebase` say; the branches whose work their upstream holds, deleted as git 2.56 deletes them. |
| `commit.rebase` | Rebasing: replaying a branch's own commits on top of another commit, `git rebase` with the merge backend, non-interactive or driven by an instruction sheet the caller supplies. |
| `commit.history` | `fixup`, `reword`, `split` — `git history`: one commit rewritten where it stands, its descendants replayed onto it and their branches moved. |
| `commit.replay` | `replay` — `git replay`: commits made again in memory onto `--onto`, `--advance` or `--revert`, and the refs that pointed at them moved in one transaction. |
| `commit.sequencer` | Replaying commits: `git cherry-pick` and `git revert`, one commit or a sequence of them. |
| `commit.merging` | Merging commits into the current branch: `git merge`. |
| `commit.stash` | `push`, `create`, `store`, `apply`, `pop`, `list`, `show`, `drop`, `clear`; the autostash a merge, a rebase or a switch makes and brings back. |
| `commit.in_progress` | `read`: which operations a worktree is in the middle of, as `git status` says. |
| `commit.message` | Commit messages as git's commands shape them. |
| `commit.trailer` | `process`, `processFile`, `format`, `iterate`, `amend`, `Settings.load` — `git interpret-trailers` byte for byte: the trailer block found as git finds it, `--trailer` added by `--where`, `--if-exists` and `--if-missing`, `--trim-empty`, `--only-trailers`, `--only-input`, `--unfold`, `--parse`, `--no-divider`, `--in-place`; `trailer.separators`, `.where`, `.ifExists`, `.ifMissing` and every `trailer.<name>.key`, `.command` and `.cmd`. `%(trailers)` and `git commit --trailer` go through it. |
| `commit.switching` | `to` — `git switch`: a commit or a branch switched to, local changes kept, or with `merge` merged into what it brings. |
| `commit.head` | HEAD as git's commands move it, and the files a command in progress leaves beside it. |
| `commit.reset` | Putting the index and the working tree back to a commit's tree: `git reset --merge` and `git reset --hard`, which is how every history-editing command is aborted; and `keep`, `git reset --keep`. |
| `commit.signing` | Sign and verify commits and tags: OpenPGP, SSH, X.509. |
| `commit.hooks` | The hooks git's history commands run around the commits they make: `git merge`, `git cherry-pick`, `git revert` and `git rebase`, and the `git commit` each of them hands a resolved stop to. |
| `transport` | `Session`: a remote, open — the one thing a fetch, a clone or a push talks to. |
| `transport.filter_spec` | A partial clone's filter, read as git reads `--filter=<spec>` and the `filter` line a server is sent: `blob:none`, `blob:limit=<size>`, `tree:<depth>`, `object:type=<type>`, `sparse:oid=<blob>`, and `combine:<spec>+<spec>…`, each part percent-encoded where it holds a character git reserves. |
| `transport.partial` | Partial clone: a repository that holds some of its objects and is promised the rest. |
| `transport.side_band` | The side-band: several streams over one, a pkt-line at a time. |
| `transport.http_settings` | The `http.*` settings for one URL, read the way git reads them. |
| `transport.hidden` | `Refs` — `transfer.hideRefs`, `uploadpack.hideRefs` and `receive.hideRefs` as git's `ref_is_hidden` reads them: what a served repository does not advertise, what a want may name, what a push may not touch. |
| `transport.promisors` | `advertisement`, `reply`, `autoFilter` — the protocol v2 `promisor-remote` capability: `promisor.advertise` and `sendFields` on a server, `promisor.acceptFromServer`, `checkFields` and `storeFields` on a client, and the filter `auto`. |
| `transport.push` | `git push`: update a remote's refs from this repository's, with the objects they need. |
| `transport.clone` | `git clone`: a new repository with a remote, the remote's refs and objects, and its default branch checked out. |
| `transport.fetch` | `git fetch`: bring a remote's refs and the objects under them, and keep them where the refspecs say. |
| `transport.pull` | `pull` — `git pull`: the fetch, then a fast-forward, a merge of `FETCH_HEAD` or a rebase from the fork point, as `pull.ff`, `pull.rebase` and `branch.<name>.rebase` say. |
| `transport.backfill` | `backfill` — `git backfill`: a partial clone's missing blobs fetched in batches by path, within a range, a pathspec or the sparse checkout. |
| `transport.refspec` | Refspecs: the rule that says which refs a fetch takes and where it keeps them, and which refs a push sends and where they land. |
| `transport.remote` | Remotes, as a repository's configuration describes them. |
| `transport.remotes` | `add`, `rename`, `remove`, `setUrl`: `git remote` changing a repository's remotes, with their remote-tracking refs, the refs' logs and every setting that names them. |
| `transport.url` | What a remote's URL names: which transport reaches it, and where. |
| `transport.fetch_pack` | Asking a server for a pack: the `fetch` command of protocol v2, and the `want`/`have` exchange of v0 and v1 when that is all the server speaks. |
| `transport.send_pack` | Sending to `git-receive-pack`: commands, a pack, and the report. |
| `transport.local` | A remote on this machine: a path, or a `file://` URL. |
| `transport.ssh` | Reaching a remote over ssh: the person's own `ssh`, started the way git starts it. |
| `transport.smart_http` | git's smart HTTP protocol: its `Options` and errors, and the interfaces of what a network opens, a dumb server's `Files` and `Early` requests, each body an `aegis.io.ReadEnd`. The engine over uplink's client is `relic_net.network`'s. |
| `transport.credential` | Credentials for an HTTP remote: git's credential helper protocol, and the prompt git falls back to, as git's `credential.c` has them. |
| `transport.credential.cache` | git's `credential-cache` client. |
| `transport.credential_cache_daemon` | Git's `credential-cache--daemon`: credentials held in memory, on a unix socket of the daemon's own, for as long as each was stored for. |
| `transport.auth` | Why a remote would not let this client in, in the terms a person needs to put it right. |
| `transport.protocol` | What a git server says first, and how its refs are asked for. |
| `transport.connection` | A conversation with a remote git service: `git-upload-pack` for a fetch, `git-receive-pack` for a push. |
| `transport.pkt_line` | Pkt-line: the framing under git's wire protocol and its long-running filter processes. |
| `transport.upload_pack` | `Server` — serving fetches, with shallow and every filter. |
| `transport.receive_pack` | `Server`, `connect` — serving pushes as git's receive-pack: quarantine, connectivity and fsck, the receive hooks, `receive.*`, report-status v1 and v2. |
| `transport.bundle` | `create`, `write`, `File.open`, `Header.read`, `listHeads`, `writeSummary`, `verify`, `unbundle`, `isBundle`: `git bundle` v2 and v3, its header byte for byte, filtered by any filter git takes, `sparse:oid=` included; a path to a bundle is fetched and cloned from. |
| `transport.bundle_uri` | `fetch`, `fetchList`, `List`: bundle URIs as git's `bundle-uri.c` takes them, a bundle or a bundle list (`mode`, the `creationToken` heuristic) unbundled before a clone or a fetch asks the server, its refs under `refs/bundles/`. |
| `transport.progress` | What a long operation says while it runs. |
| `transport.remote_helper` | `Helper`, `Spec`, `allowed` — `git-remote-<name>` run as git runs it: capabilities, options, `list`, `connect`, `fetch`, `import` (through `fast.importer`, `bidi-import` answered), `push`, `export` (through `fast.exporter`, with the helper's marks), private refs by its `refspec`. |
| `transport.policy` | Which transports a remote may be reached through, as git's `is_transport_allowed` decides it. |
| `submodule` | Submodules: repositories a superproject records by commit, at a path, with `.gitmodules` saying what each is called and where it comes from. |
| `submodule.gitmodules` | `.gitmodules`: which submodule lives at which path, and where its repository comes from. |
| `submodule.gitlink` | A gitlink's directory in the working tree: whether a repository is there, and which commit it has checked out. |
| `patch` | `parse`, `Patch`, `FilePatch`, `Fragment`: git patches and plain unified diffs read as `git apply` reads them, from whatever surrounds them; `lines` and `choose`, a patch's lines as `diff.hunks` has them and the patch of some of them. |
| `patch.am` | `start`, `proceed`, `skip`, `abort`, `quit` — `git am` with `--3way`, its state in `rebase-apply` as git keeps it. |
| `patch.commit_diff` | `parts`, `write`, `configured` — a commit's diff as `git log -p` and `git show` write it: a merge's by `--diff-merges` and `log.diffMerges`, first parent, each parent, combined, dense or the remerge diff. |
| `patch.mail` | `split`, `info` — `git mailsplit` and `git mailinfo`. |
| `patch.format` | `format` — `git format-patch` byte for byte: numbering, the diffstat, binary hunks, a cover letter, base information, threading and attachments. |
| `patch.apply` | `apply` — `git apply` to the working tree, the index or both: renames, copies, modes, binary hunks, `-R`, `--3way`, `--reject`, `--check`, whitespace checked or fixed, nothing written unless every file applies. |
| `patch.range_diff` | `write`, `compute` — `git range-diff` byte for byte: two series' patches as git reads them out of `git log -p`, paired by git's own solver, and the diff of each pair; `--creation-factor`, `--left-only`, `--right-only`, `--no-notes`, `--no-patch`, colour in dual colour or not. |
| `grep` | `grep` — `git grep` over the working tree, the index or a tree: fixed, basic and extended patterns with back-references, `--and`/`--or`/`--not` and `--all-match`, `-i -w -v -n -l -c`, context, `-p` and `-W` with git's `diff` driver function lines, pathspecs, binary files, written as git writes it, in colour under `color.grep.<slot>`; `-P` through the caller's `Matcher`. |
| `archive` | `archive` — `git archive` as tar or zip, git's bytes: the pax comment, `--prefix`, `export-ignore`, `export-subst`, `tar.umask`. |
| `archive.remote` | `remote` — `git upload-archive` and `git archive --remote`: the arguments as git's remote archiver reads them, the archive on the side band, git's words for each refusal. |
| `pretty` | `formatCommit`, `Context`, `Decorations`, `Colors` — git's `--format` placeholders for one commit, the mailmap's names, decorations, notes, signatures, `%(trailers)` with every option and colour as `git log --color` writes it among them. |
| `pretty.filter` | `Filter.init`, `next`, `matches` — the commits `git log` shows by `--author`, `--committer` and `--grep`, with `--all-match`, `--invert-grep`, `-i`, `-E`, `-F`, the mailmap's names and the notes; `-P` through the caller's `Matcher`. |
| `pretty.graph` | `Graph`, `configuredColors`, `configuredIndent` — `git log --graph`: the lines that join commits, drawn beside a log's entries and their diffs, with `--graph-lane-limit`, `--graph-indent`, `--left-right`'s marks and `log.graphColors`. |
| `pretty.log` | `writeEntry`, `parse`, `configured`, `configuredAbbrevCommit`, `configuredShowSignature` — a log's entry for a commit in git's built-in formats (`raw`, `medium`, `short`, `full`, `fuller`, `oneline`) with its `commit` line, decorations, signatures and notes; the format by name, prefix, `pretty.<name>` alias or `format.pretty`. |
| `pretty.refs` | `Listing`, `listRefs`, `listBranches`, `listTags`, `branchFormat`, `versioncmp` — `git for-each-ref`, `git branch --list` and `git tag --list` byte for byte: every `%(...)` atom git has for refs, `*` peeling, dates in every mode, `align` and `if` blocks, four quoting styles; `--sort` with version sort and `versionsort.suffix`, `--contains`, `--no-contains`, `--merged`, `--no-merged`, `--forked`, `--points-at`, `--exclude`, `--start-after`, `--include-root-refs`, `--count`, `--omit-empty`, `branch.sort`, `tag.sort`; `%(color:...)` and `git branch`'s `color.branch.<slot>`. |
| `pretty.shortlog` | `Shortlog.init`, `add`, `addCommit`, `write`, `configured`: `git shortlog` by author, committer, trailer or format, with `-s`, `-n`, `-e` and `-w`. |
| `clean` | `clean` — `git clean`: `-n`, `-f`, `-ff`, `-d`, `-x`, `-X`, `-e`, pathspecs, repositories inside the tree left alone, git's lines. |
| `fast` | git's fast-import stream. |
| `fast.importer` | `import`, `Marks` — `git fast-import`: every command, its dates, marks files and notes fanout, branches updated as git updates them. |
| `fast.exporter` | `write` — `git fast-export` byte for byte: marks, renames, tags, signatures, refspecs. |
| `maintenance` | `writeCommitGraph`, `writeMidx`, `repackMidx`, `expireMidx`, `writePackBitmap`, `writeMidxBitmap`, `writeConfiguredCommitGraph`, `repackRepository`, `packRefs`, `expireReflogs`, `prune`, `unreached` (`git fsck`'s dangling objects) and `reachableObjects` (git's `pack-refs`, `reflog expire` and `prune`, with `gc.reflogExpire*` and `gc.pruneExpire`). The format modules own the bytes; these operations gather through the object database, diff and revision walk. Fetch applies `fetch.writeCommitGraph`; configured maintenance applies `gc.writeCommitGraph` and the bitmap settings. |
<!-- END MODULES -->

Git LFS is a module of its own, `relic_lfs`, over the same core: LFS
without git-lfs, from the pointer and the store to clone and push with LFS,
transfers, locks, custom agents and a server. What it takes and hands back
are relic's types, a `relic.repo.Repository` among them. Its namespaces:

<!-- BEGIN LFS MODULES -->
| Module | Purpose |
|---|---|
| `filter` | Native LFS filters selected by an operation owner. |
| `clone` | Clone with native LFS checkout and downloads. |
| `netrc` | `~/.netrc`: a login and password per host, which git-lfs reads before it asks any credential helper, read as git-lfs reads it. |
| `ssh` | Git-lfs's pure-ssh protocol: `ssh <host> git-lfs-transfer <path> <operation>`, and the objects and locks it moves without HTTP. |
| `hooks` | The work of the hooks `git lfs install` writes, done in process, so a repository set up by git-lfs works on a machine that has no git-lfs. |
| `push` | What git-lfs's pre-push hook does, done in process by a push: other people's locks checked, and the LFS objects the pushed commits point at uploaded, before any ref is sent. |
| `locks` | Locks on paths, held on a remote's LFS server: git-lfs's locking API, the read-only working files it keeps for paths marked `lockable`, and the check a push makes against other people's locks. |
| `files` | `list` — `git lfs ls-files`: the files of the checkout, of a commit or of a history that are kept in LFS, and whether each one's content is in the working tree and in the store. |
| `fsck` | `check` — `git lfs fsck`: objects missing, corrupt or of another size, and files that should be pointers and are not, or are not written as git-lfs writes one. |
| `prune` | `plan` and `delete` — `git lfs prune` in two steps: which objects of the store nothing here needs and the remote has, and their deletion, each looked at again before it goes. |
| `track` | `track`, `untrack` and `list` — `git lfs track` and `git lfs untrack`: which patterns the attributes files keep in LFS, written byte for byte as git-lfs writes them, with every other line of the file left as it is. |
| `transfer` | Moving LFS objects between this repository's store and a remote's, as git-lfs moves them: the batch API and the basic transfer adapter. |
| `custom` | Custom transfer adapters: `lfs.customtransfer.<name>`, the programs git-lfs hands its transfers to, one line of JSON each way. |
| `api` | The Git LFS server a remote has, and how it is reached: where its API is, who the person is to it, and the HTTP requests that carry both. |
| `settings` | git-lfs's configuration and `.lfsconfig`, read as git-lfs reads them. |
| `server` | `Backend`, `Store`, `Directory`, `S3` — a Git LFS server as a handler for uplink's server: the batch API, basic transfers into the caller's store (a directory, or S3-compatible storage through signed URLs), the locking API, authorization by the caller's hook. |
<!-- END LFS MODULES -->

The network is a module of its own too, `relic_net`, over the same core:
`network`, the `transport.Network` a `Means` holds, and git's smart HTTP
served on uplink's server. Its namespaces:

<!-- BEGIN NET MODULES -->
| Module | Purpose |
|---|---|
| `http_backend` | `Backend` — git's smart HTTP served on uplink's server: clone, fetch and push over `http://`. |
<!-- END NET MODULES -->

Native LFS belongs to the operation owner. Use `relic_lfs.filter.load(gpa, io, &repo,
.{ .fetch = fetcher })` to load native LFS alongside configured program filters,
then give that collection to `repo.loadWorktree` as `.{ .drivers = &filters }`, or to an operation as its `grants.filters`. `repo.loadFilters` loads
ordinary program filters unless its options supply a native provider. Use
`relic_lfs.clone.clone` for clone with native LFS downloads, and `relic_lfs.push.push` for
push with LFS locks and uploads. Transport's lower operations accept neutral
filter-loading and content-preparation callbacks. A snapshot that needs native
LFS supplies `relic_lfs.filter.provider` in `CaptureOptions.native_provider`; the
snapshot redirects its writes to its private store. Checkout reports unavailable
native content in `native_fallbacks` and `filter.Report.native_missing`.


Public declarations document their contracts. A refusal is a named error. For a refused
repository format or extension,
pass a caller-owned `repo.Diagnostic` in `Repository.OpenOptions.diagnostics`:
its `unsupported_setting` survives a failed open, and `deinit` releases its copy.
Pass the same output to `refreshConfig` or `writeCommit`, or through
`writeTag` options. Each call clears it; the repository never retains it.
A refresh that changes the hash or ref backend requires reopening and returns
`ObjectFormatChanged` or `RefStorageChanged`, keeping the old configuration and store.

A ref transaction acquires and validates every loose-ref lock, and puts each new
value in its lock, synced as `core.fsync` asks, before it changes any ref. It
holds a few files open however many refs it changes. Its commit is the same
sequence of per-ref renames and reflog appends that git's files backend
performs, not one filesystem transaction: an I/O error after commit starts may
leave a prefix installed, and the caller must reread the affected refs before
retrying.

## Scope

- **No pseudo-merge bitmap extension or incremental MIDX chains.** `UnsupportedBitmapOptions` and `ChainUnsupported` name these; ordinary pack and MIDX bitmaps are read and written. An unusable optional accelerator falls back to the object walk.
- **A damaged commit-graph or multi-pack index stops no read.** git dies on a commit-graph once a walk meets a parent row past its tables; relic passes the file over and reads the commits. git dies on a multi-pack index with another signature or version; relic passes it over and asks each pack's own index. `Odb.verify` names such a file in `Report.findings`.
- **`working-tree-encoding` for UTF-16 and UTF-32 only.** Any other character set is refused by name.
- **Commit, log and mail character sets: these, and no other.** A commit's `encoding`, `i18n.logOutputEncoding`, `i18n.commitEncoding` and a mail's `charset` may name UTF-8, US-ASCII, the ISO-8859 sets, the Windows code pages 874, 932 and 1250 to 1258, IBM866, KOI8-R and KOI8-U, Macintosh, Shift_JIS, EUC-JP, EUC-KR, GB2312, GBK, GB18030 or Big5, by the names glibc's or Apple's iconv takes for them. Any other that git would convert through iconv, such as ISO-2022-JP or UTF-7, is refused by name.
- **No Negotiate or NTLM** authentication, to a server or a proxy; refused by name. **No GSS-API (Kerberos) to a SOCKS5 proxy:** it is never offered, so a proxy that takes nothing else refuses every method and the fetch stops with `ProxyAuthenticationRequired`.
- **LFS without tus.** The tus adapter is refused by name; custom transfer adapters run as git-lfs runs them.
- **A promisor fetch's pack takes every `.gitmodules` and `.gitattributes` it lacks as promised,** where git asks whether a promisor pack names the blob. With nothing configured, a fetch still checks what it receives, at git's levels with `.`, `..` and `.git` in a tree refused (`fsck.baseline`), where git checks nothing; `fetch.fsckObjects=false` checks nothing.
- **`repack --drop-filtered` drops promisor blobs only.** A blob the filter leaves out that no promisor remote has, one committed here, is still packed apart, where git 2.56 deletes it with the old packs and leaves the repository missing it.
- **A fetch that takes packs by URI keeps none of them after.** git 2.56's fetch leaves its main pack's `.keep` when packfile URIs came (it records that lock for removal only when the fetch asked to keep the pack), so gc never repacks it; relic removes it as after any fetch. Nor does relic keep a pack of no objects, as git's fetch does when every object it asked for came by URI.
- **Dumb HTTP** is cloned and fetched from as git's walker does (loose objects, packs, alternates), never pushed to: git pushes there over WebDAV, `DumbHttpPushUnsupported`. A depth, a date or an exclusion is `DumbHttpShallow`; git refuses the first two and silently fetches everything for an exclusion (remote-curl.c:1175), which relic refuses on purpose. A remote helper is spoken to through `connect`, `fetch`, `import`, `push` and `export`; one with only `stateless-connect` or `get` cannot fetch here, `HelperCannotFetch`.
- **A remote is changed in one write, or not at all.** git writes `config` once for each setting of a `git remote` command, and one that fails half-way leaves the rest. A URL to replace or remove is named whole, where git takes an expression. A `branch.<name>` with several `merge` settings loses them with its remote; git leaves them for a remote that is gone. A symbolic ref in the renamed remote that names a ref elsewhere keeps it. A remote is not renamed into another's name, nor over it, as none is added so: git renames it, and the two may fetch to one ref.
- **A submodule is refused before it is cloned.** `submodule.add` asks everything first, a path outside the sparse checkout, an ignored one and an unmerged `.gitmodules` among it, where git finds some of it out with the clone made. A path is taken as it is written, not as a pattern, but where `core.ignoreCase` is set in the case the index or the disk has its names in. One inside another repository is `UnsafePath`, where git clones there and stages nothing. A URL that `git fsck` refuses in `.gitmodules` is `DisallowedUrl` here too. With no `.gitmodules` in the working tree `setUrl` and `setBranch` write none, where git makes one that holds the one setting. A clone that a failed add left with no file checked out is `GitDirExists`, and is finished with `force`; git adds it with every file gone. One the sparse patterns take in is added with `.gitmodules` whether they take that in or not, where git stops with the submodule staged and `.gitmodules` not.
- **No editor for a note.** Refused by name.
- **A merge or a fast-forward never replaces a populated submodule by a file.** It is refused as `UntrackedWouldBeOverwritten`, as a checkout refuses it, where git deletes the submodule's directory, uncommitted work included.
- **`apply` with the index compares content where a stat differs.** git says "does not match index" until the index is refreshed; this reads the file and agrees when its content does. A tracked file past a symbolic link never matches.
- **`apply` refuses a new file below another file on Windows too.** A patch that makes `a/b` where `a` is a file is `PatchDoesNotApply`; git for Windows ends well there and writes nothing, and on other systems git refuses it as well.
- **`apply --3way` never replaces a file it did not read.** A rename or a copy onto an untracked file, or a tracked one with changes of its own, is refused as it is without `--3way`, where git replaces the file. With `--cached`, a file missing from the working tree stays missing, where git writes it back.
- **An add takes both of two new files whose names differ in case alone,** under `core.ignoreCase` on a disk that keeps them apart. git refuses the whole add (`will not add file alias`).
- **An add of a directory typed in another case than the disk's takes what the disk opens by that name,** on a disk that folds case. `git add src` where the disk has `Src` adds nothing and says nothing.
- **An add of everything that takes out a deleted `.gitattributes` goes by it for no file.** git takes the files in the index's order and keeps the rules it has read: where a changed file's name sorts before it, as `.editorconfig` does, that file and the ones after it are still stored as the deleted file said.
- **An add of a file's name with a `/` after it is refused on Windows too.** git for Windows takes `a/` for the file `a`; on other systems git refuses it as well.
- **`stash --keep-index` puts a staged file outside a sparse checkout's patterns in the working tree, whether the index is sparse or full.** git does with a full index; with a sparse one it leaves the file out, and then refuses to pop the stash.
- **A stash takes a path staged with `add -N`.** git refuses the whole stash while the path's file is there (`Entry 'a' not uptodate. Cannot merge.`), and with it a merge or a rebase under `--autostash`; relic's stash has the file with its content.
- **A stash takes a file of `HEAD` that stands again where files staged as new were in a directory of its name.** git refuses to stash there (`'a' appears as both a file and as a directory`).
- **A stash is refused where it would lose an untracked file.** One that stands where a file of `HEAD` goes back, ignored or not, is `UntrackedWouldBeOverwritten` unless the stash takes it, and so for a merge or a rebase under `--autostash`; git writes over it, or deletes the directory it is in.
- **`stash push` with paths puts back a staged path marked `skip-worktree`,** as a push of everything does. git makes the stash and then stops with an error, the path still staged and the stash on the list.
- **A stash never touches a file marked assume-unchanged that is no part of it.** Such a file's changes are nothing to stash, and it stays as it is, changed or gone. `git stash push` writes `HEAD`'s file over it when something else is stashed, and what it held is in no stash; git's own `--autostash` leaves it. Where the path is staged otherwise than `HEAD` has it and the file is not what is staged, the stash is `LocalChangesWouldBeOverwritten` before anything is made, where git makes the stash, leaves it on the list and refuses to reset.
- **`maintenance.migrateRefs` refuses where a ref cannot be read.** A damaged or an empty ref file, whatever `packed-refs` has under its name, is `UnreadableRefs` before anything is changed, and `unreadable` names each; `pass_over_unreadable` goes on without them. `git refs migrate` goes on, and the ref is gone.
- **An autostash that comes back with its index, under `stash.index`, resets nothing.** git runs `stash apply --index`, whose reset makes `ORIG_HEAD` the new head, no longer the one before the merge or rebase, and after a merge leaves the autostash on the stash list as well.
- **A switch with `merge` that is refused all the same changes nothing.** What was staged is staged again; `git switch --merge` brings it back unstaged. A `CHECKOUT_AUTOSTASH_HEAD` that a killed switch left goes on the stash list before the next one puts anything aside.
- **An autostash stays on the stash list where only its index has a content.** What was staged one way and changed again in the file comes back unstaged, as in git; the content that was staged is then in no file and, unless `HEAD` has it, only in the stash, which git drops. The outcome says `applied_and_stored`. `stash.pop` without its index drops the stash, as `git stash pop` does.
- **A switch, a merge or a fast-forward is refused where a staged file has no room beside the files it brings.** One staged where a directory of theirs goes, or under a path that is a file of theirs, is `DirtyIndex`, or `UntrackedWouldBeOverwritten` where the two are one name only on a disk that folds case; git makes the move and drops what was staged, and its file with it.
- **A file restored by its path never replaces a directory that holds an untracked file.** `worktree.engine.writePaths` with `replace_directories` takes a directory in the file's way with the tracked files in it, changed or not, and the ignored ones; one that holds anything else, a repository among it, is `UntrackedWouldBeOverwritten` with nothing touched. `git checkout <tree> -- <path>` and `git restore` delete the directory with all it holds.
- **A rebase passes over an `update-ref` line for the branch it rebases,** which it moves itself. git stops there, the branch moved already.
- **`apply` writes no path outside the working tree.** Such a path is refused as invalid with nothing written; there is no `--unsafe-paths`.
- **A binary hunk in a written patch is this package's deflate.** It decodes to the same file; the compressed bytes are not zlib's. A cover letter's shortlog under a mailmap is refused by name.
- **`am` reads mailboxes only.** StGit and Mercurial patches are refused by name, as is a mail in a character set relic does not convert (above).
- **A driver's `algorithm` is its own files' alone.** git, once one file's `diff.<driver>.algorithm` is taken, goes on with it for the files after it in the same diff.
- **`grep -P` only through a caller's matcher.** Without one, Perl expressions are refused by name; back-references follow glibc's matcher, which git uses on Linux and builds in for Windows, where macOS's differs.
- **A deflated zip entry is this package's deflate,** decoding to the same file; a stored zip and every tar are git's bytes. `export-subst` leaves `%N` as it stands, as git does, and refuses `%(describe)`, relative and human dates, wrapping and padding by name; colour is written only where a `%C(always,...)` asks, as git's.
- **A last line without a newline gets one where a chosen line comes after it.** `diff.hunks`, `worktree.partial` and `patch.choose` keep the two lines apart; a patch of `git add -p` edited to the same choice joins them into one.
- **A line that was not chosen stays as it is when others are discarded.** Where a file is another one once it is stored and written again, by a filter that strips or by its line endings, `worktree.partial.discard` of some lines is `OtherLinesChange` with nothing written, unless `others` asks for git's way; `git checkout -p` changes the rest of the file and says nothing.
- **No interactive `clean`.**
- **`mv` leaves whole what it cannot move.** Under `-k`, a directory the filesystem will not rename keeps its files and its entries, where git 2.56 moves the entries and removes the directory; a missing or unusable parent of the new name is found by the checks, a dry run's too. Without `-k`, a move that fails at a later source puts the earlier ones back, where git leaves them renamed. A directory moved out of the sparse cone keeps the files no entry has, where git removes them with it.
- **`range-diff` over commits that are not merges.** `--diff-merges` and `--remerge-diff` are not offered; the notes compared are `core.notesRef`'s (or `refs/notes/commits`), not `--notes=<ref>` or `notes.displayRef`, and no `git log` arguments follow the ranges.
- **Ref listings in columns.** `--column` is not offered.
- **`info/` is made by `init` with or without a template,** where git makes it only from one. A template's configuration keeps the spelling of a key `init` sets again, where git writes its own.
- **A configuration file's unfinished last line is ended before anything is written after it.** After a value whose last backslash continues it onto a line that is not there, or before a copied section where the file's last newline is missing, git 2.56 writes the new header into that value, which changes it and loses the new setting. relic writes the missing line breaks first; git reads the file with the old value as it was.
- **A root process is root.** git takes a repository owned by the user `sudo` ran it for (`SUDO_UID`) as the current user's; this package reads no environment, so `OpenOptions.ownership` is where a caller says otherwise.
- **git's fsmonitor daemon is asked, never started.** With `core.fsmonitor=true` and no daemon listening, every file is looked at and the index keeps `builtin:fake`, where git starts `git fsmonitor--daemon` first. A daemon git keeps outside the git directory, for a repository on a network volume with `fsmonitor.allowRemote`, is not found, and such a repository is looked at in full.
- **fast-import does not check signatures, and fast-export does not anonymize.** git's `--signed-commits=*-if-invalid`, `rewrite-submodules-*` and `export-pack-edges` are refused by name; fast-export takes no path limit and no `--reencode=yes`.
- **A rebase sheet's instruction with an empty argument keeps its blank** (`exec `, `reset `, a `merge ` with no commit) when relic writes the sheet back, where git 2.56 writes the command alone, which it then refuses as missing its argument; git reads relic's line as the same instruction.
- **No `-s subtree` strategy name.** The `-X subtree` forms are read.

## Platforms

| Platform | What it uses there | Tested |
|---|---|---|
| Linux | The executable bit, symlinks, and one `statx` per entry for the index's `dev`, `uid` and `gid` alongside everything `std.Io` reports | `ubuntu-latest` in CI, Debug, ReleaseSafe and ReleaseFast |
| macOS | The same through `fstatat`, and `getattrlistbulk(2)` for a whole directory at once where the volume has it, which the walk falls back from on `ENOTSUP`; `fsync` is writeout-only, which is git's own default here | `macos-latest` in CI, Debug and ReleaseSafe |
| Windows | No executable bit and no `dev`, `uid` or `gid`, so the index's mode is preserved rather than invented and those three are zero; symlinks may be refused, in which case the link target is written as file content and the outcome says so; renames retry on a sharing violation | `windows-latest` in CI, Debug and ReleaseSafe |

Paths in trees and in the index are always `/`-separated byte strings; the
working-tree layer converts. `core.ignoreCase` is honoured in matching, and a
tree carrying two entries that differ only in case, or one whose name folds to
another's directory, is refused on a filesystem that folds case rather than
having one written over or through the other.

`bay check -Dtarget=…` compiles everything, tests included, without
running it, and CI does that for `x86_64-linux-gnu`, `aarch64-linux-gnu`,
`x86_64-linux-musl`, `x86_64-windows-gnu`, `aarch64-windows-gnu`,
`x86_64-macos` and `aarch64-macos`.
32-bit targets are not among them, as reactor, which relic is built on, has none.

## Built with

Three modules, `relic`, `relic_lfs` and `relic_net`, over one core, with [conduit](https://github.com/pedronaugusto/conduit) for
running programs, [reactor](https://github.com/pedronaugusto/reactor) for Unix sockets and for syncs that hold up no other task, [sweep](https://github.com/pedronaugusto/sweep) for git's globs,
[parallax](https://github.com/pedronaugusto/parallax) for line diffs and merges,
[warp](https://github.com/pedronaugusto/warp) for checksums and DEFLATE,
[hold](https://github.com/pedronaugusto/hold) for tar archives,
[airlock](https://github.com/pedronaugusto/airlock) for durable writes, and
[xenoglyph](https://github.com/pedronaugusto/xenoglyph) for the Unicode composition behind `core.precomposeUnicode`. Conduit carries its libc linkage on POSIX; Windows needs
no C runtime. SHA-256 comes from `std.crypto`; SHA-1 is in the package.

`relic_net` takes three more: [uplink](https://github.com/pedronaugusto/uplink) for HTTP and TCP,
[cloak](https://github.com/pedronaugusto/cloak) for TLS's certificates, keys and trust, and
[almanac](https://github.com/pedronaugusto/almanac) for HTTP's dates. `relic_lfs`
takes [strand](https://github.com/pedronaugusto/strand) for the JSON Git LFS's servers and custom agents send.
All four are lazy dependencies: a project fetches strand when its `build.zig` calls `lfs`, and all four when it calls
`net`.

[preflight](https://github.com/pedronaugusto/preflight) supplies the build and CI gate, and
[shakedown](https://github.com/pedronaugusto/shakedown) supplies the tests' clocks and fault plans. Both are dev dependencies, which [bay](https://github.com/pedronaugusto/bay) gives relic's own development and a project that depends on relic never sees.

## Testing

Development runs through bay.

Local build scripts clear `.zig-cache/{o,h,z,tmp}` above the measured cap through preflight; run `bay cache` before direct Zig builds (only a rebuild is lost).

```sh
bay test --test-timeout 60s   # the suite, and the examples, which are run
bay test -Dtest-filter=hooks --test-timeout 60s   # run matching tests while developing
bay examples      # the examples on their own
bay check         # compile everything, including the tests, run nothing
bay check-imports # named source layers and dependency owners
bay test -Dlong-comparison -Dtest-filter=testing.compare --test-timeout 30m   # hundreds of cases a test of the generated comparison with git
bay test --fuzz   # the fuzz tests, until stopped
bay docs -- usage --check   # the Usage block against the example
```

Every test runs under `std.testing.allocator` and `std.testing.io`, against
real directories. CI runs in tiers. Every push runs the source checks and the
Debug suite on Linux, and compiles every other target; the run that lands a
change on main adds the Debug suite on macOS and Windows; a release adds
ReleaseSafe on all three platforms, ReleaseFast on Linux and ReleaseSmall as a
compile check; ThreadSanitizer runs every night, on Linux. Each parity corpus seed has its
own named test, and the hosted jobs split the suite test by test, balanced by
the durations the last run recorded. A test that stalls is reported by name.
The package's own benchmarks are in `bench/`: `bay bench` builds them,
and [bench/README.md](bench/README.md) says how to run them. CI only compiles
them.

**The fixtures are generated by the git on the machine at test time**, in a
temporary directory, and compared byte for byte where the format is exact.
Because they come from git and not from a file in this repository, a format
change arrives as a red build rather than as a silent divergence. CI runs
the suite against git's latest release, and a workflow started by hand runs
it against git's own main branch. A machine with no git skips those tests
instead of failing them, and an older git than 2.56.1 stops the run before
they start. What is compared:
an index at each version read and written
back; a repacked repository walked against `cat-file --batch-all-objects`,
once with offset deltas, once with reference deltas, and once under SHA-256;
`addAll` and `writeTree` against `add -A` and `write-tree`, including under
`core.autocrlf` with `* text=auto`; `status` against `status --porcelain`;
`list` against `ls-files`; name-status, numstat and the unified patch against
`diff-tree` and `diff`, with the `@@` header checked at four context widths;
`worktree list` before and after an add, a lock, a prune and a remove;
clone, fetch and push against `git http-backend`, git's own ssh transport
through a stand-in, relic's upload-pack and receive-pack (hooks, their
quarantine and `receive.*` included) and relic's HTTP backend, with refs, reflogs,
`.git/shallow` and `.promisor` files compared; merges, cherry-picks, rebases
and rerere against the git that made the fixture, state files and reflogs
included; `for-each-ref`, `branch` and `tag` listings under every atom, sort key and filter; `interpret-trailers` under every option and `trailer.*` rule, and `%(trailers)` in `log` and `for-each-ref`; `describe` (with `--contains`), `shortlog` and `check-mailmap`
under each of their options; notes added, appended, copied, removed and
merged under every strategy, commit for commit, fanout included; a bundle's
header byte for byte and what git unbundles from it, and git's bundles read
and fetched from; a bisection step by step, its state files, refs, logs and
checkouts, through skips, `--first-parent`, pathspecs, replay and `run`; LFS transfers and locks against git-lfs on a local server; a pack
this wrote against `git verify-pack -v` and `git index-pack --verify`, with
and without deltas and with either delta kind; the reachable object set
against `git rev-list --objects --all`; drawn repositories, each operation on
the working tree run by git in one twin and by relic in the other, and what is
left of both (`SHAKEDOWN_SEED` and `SHAKEDOWN_CASES` set what is drawn); a repository whose loose objects have
all moved into a pack read back object for object; and `git fsck` silent about
everything written.

**The suite is a guest on the machine it runs on.** Every process it starts
— git, git-lfs, gpg, gpgsm, ssh-keygen, OpenSSL, the suite's own helpers —
runs with the system's git configuration off (`GIT_CONFIG_NOSYSTEM`), a
scratch `HOME` holding the only global configuration it reads, a scratch
`GNUPGHOME` where gpg is involved, no ssh or gpg agent of the person's, and no
prompt. gpg's daemons for a scratch home are stopped with it. GnuPG homes
are under `.zig-cache/gpg` by default. From a long checkout, pass
`-Dgnupg-fixture-root=/short/path` to give the agent's Unix sockets a short
root; only the random private homes beneath that root are removed.
The tests that
exercise the person's credential helpers point git at stand-ins, and check
each one answers as a stand-in before anything is asked of it, so no test
reaches a real keychain.

Concurrency is tested rather than hoped for. A second process takes
`index.lock` exactly as a running git does; the same test shows git refusing
that lock, and this refusing it by name and leaving it alone. A stale lock is
reported with its process id and never removed. A `gc` packs the objects under
a reader's feet and every one of them still reads back.

git's published security fixes are a regression suite: each of the 49 that apply to relic is a test in `src/testing/security/`, one file per kind of hole, named for its CVE and the git test it mirrors.

Seventy-six fuzz tests. Most of them take arbitrary bytes and hold a parser to
one rule — any input either parses to a value or returns a named error — and
between them they cover every format relic reads: the object formats, packs
and their indexes, the index file, refs, reftable and reflogs, config and
attributes, the accelerators, packet lines and the wire
protocol's answers, credential helper answers, filter specs, LFS batch and
lock answers, TLS handshake messages and private keys, the merge state
files, mailmaps, bundle headers, notes trees and the bisect log's quoting.
The notes fuzzer also edits a notes tree against a map and reads back what it
wrote. Five check
lock answers, TLS handshake messages and private keys, the merge state files,
patches, mailboxes, binary hunks and dates. Five check
files, patches, mailboxes, binary hunks, regular expressions, dates and
pathspecs. Five check
more than that. The diff fuzzer applies the
edit script it produced and checks that it reproduces the other side, which is
the property that catches an off-by-one nothing else would. The
collision-check fuzzer asserts both that the name is SHA-1's name and that
nothing reached by chance is flagged. The delta fuzzer decodes every delta it
encodes and compares it with what it was encoded from. And the pack fuzzer
writes a pack of random objects, some of them deltas, then reads it back and
rehashes every one against the name its index gives it. The merge fuzzer
merges three random blobs and proves that an unchanged theirs preserves ours
byte for byte. `bay test
--fuzz` builds the suite a second time with the instrumentation on and runs
them until stopped, keeping a corpus per property under `.zig-cache/f` and
printing a web address where the coverage is.

Two pack shapes cannot be made with `git repack`, so the suite writes the
packs itself: two reference deltas naming each other, and a chain a thousand
deep. The first is a named error and the second resolves without recursing.

## Licence

MIT. See [LICENSE](LICENSE).
