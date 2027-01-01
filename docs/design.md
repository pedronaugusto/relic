# Relic design

Relic implements repository formats and operations as a Zig library. Public
namespaces publish concerns; implementation files own state and import the
implementations beneath them directly.

## Purpose

- For a program that holds a git repository in its own process: an editor, a
  review tool, a forge, a build or package tool, an application that keeps its
  history as git. Not for a person at a shell.
- Best at: changing a repository exactly as git does, so git and the program can
  work on the same one, and losing no work: nothing unread is overwritten, a
  write is whole or absent after a crash, a refusal has a name.
- Whole for that: every change to a repository's state that takes more than one
  file or ref to be right, and every answer about it that a caller could only
  get by knowing git's rules. Where that is missing, the program starts git or
  writes git's files by hand.
- Left to others: drawing and asking; what two public calls make in a few lines;
  one-off tools for a person; other storage than git's own; authentication that
  needs a system library.

## Owners and layers

Hash and object representations underpin codecs and the object database. The
object database owns loose objects, packs, indexes and receipt of new objects.
Reference stores own reference transactions, reflogs and special files. The
index and checkout own staged entries, conversion and working-tree writes.
Walks, diffs, patches and merges build on these owners. Repository operations
compose them through an opaque Repository and its accessors.

Publishing facades expose the public vocabulary without executing operations or
owning mutable state. Production implementation imports point downward rather
than through publishing facades. Test fixtures live in testing modules and do not
create production dependencies upward. Stateful owners release their resources
through deinit. Public functions group policy and optional inputs in named options, with one
canonical operation instead of parallel With variants. Index.read is the
constructor exception: reading describes its creation operation. Index read options name
the timestamp resolution: a repository measures its own once, at its first index, and
opening one writes nothing.
Tree, commit and ancestry inputs group the participating object names, keeping
operation policy in a separate options value. Public functions name error sets
and distinguish refusal from an empty successful result.

LFS owns its pointer format, object store, commands, transfer policy and lock
cache. Checkout accepts neutral native-filter providers and drivers; it does not
know LFS commands or storage. Clone and push accept neutral callbacks that upper
LFS composition supplies. A native filter session owns its resources and copies
configuration needed after the caller returns. Snapshot redirects object writes
through the same provider contract. Operation I/O is supplied by the caller. Cached native process buffers preserve
unconsumed bytes, but each exclusive stream borrow binds reads and writes to the
current operation. SSH holds its mutex through the request and answer; custom
adapters have one caller per conversation. Read/write failures and cancellation
return explicitly and never publish a partial lock cache.

## Publication and failure

Receiving a pack acquires an independently owned keep token before publication.
The receiver retains that token until all reference transaction work finishes,
including HEAD and FETCH_HEAD where applicable. Cleanup removes only the token
it owns. Cancellation cleanup releases it without cancellation interrupting the
release. Repacking preserves packs protected by another operation. A failed ref
transaction cannot expose refs to objects that collection has already removed.

Airlock owns replacing a file and making it durable. A lock is an airlock temp
named `<path>.lock`, created exclusively; relic adds git's protocol over it, the
backoff while another process holds it and the holder's pid in its first bytes,
and never breaks one. A transaction over more than a few loose refs closes each
lock once the new value is in it and synced, and finds it again by its name to
rename or remove it, so what it holds open does not grow with it. A replacement
that has no lock, a state file, is an airlock temp renamed over its name. Relic
chooses each file's
`Sync`: none; the bytes ordered before the name, with the end of the batch making
them durable (`Odb.syncBatch` flushes the fan-out directories loose objects were
written to or found in, once each, and `objects` above them, since another writer
may have left either unsynced; a written pack, or one received that is there
already, flushes its directory); or the bytes
durable before the name appears, as git's `core.fsync` makes them, with the
directory too when a lock is asked to. A filesystem that cannot keep the level is a
named error, never a weaker promise. Each raw sync is made through reactor's
`syncLaneFor`: on the runtime's `sync` lane for a task of a `reactor.Runtime`,
on the calling thread anywhere else. `Odb.makeDurable` and a durable checkout sync
the files they cover and the directories that received them as one airlock batch,
one flush of each volume. Object publication is ordered before refs, and a
file's bytes before its name. Tests inject faults through airlock's seam, which
sees every raw call a publish makes, and hold a task at one of them with its gate.

`Odb.holdWrites` keeps what is written in memory, as libgit2's mempack does,
until `writeHeld` puts it on the disk as one pack or as loose files, or
`dropHeld` lets it go. It is a state of the one database, not another store
beside it, so everything that writes objects writes there, streams and packs
being filled among them, and everything that reads finds them. Every ref and
index is preceded by `Odb.syncBatch`, which refuses while an object is in memory
alone: none can name one that a crash would lose. After a write that failed
everything is in memory still, and is written by the next.

LFS pagination treats an absent or empty cursor as termination. Each traversal
remembers every nonempty cursor and refuses a repeated or cyclic cursor. A failed
traversal returns an explicit error and preserves the previous lock cache; a
partial page sequence never becomes successful cached state.

## Parsing and matching

One bounded expression parser and execution core supports boolean and search
adapters. Adapters choose newline policy while sharing syntax and matching
semantics. Parsing, program size and execution work are bounded so adversarial
patterns fail explicitly. Common small programs use bounded stack scratch;
larger programs allocate checked owned scratch.

One line pattern stands over that core for every line search: a fixed string, an
expression, or the caller's matcher under `-P`. `git grep` and a log's filter ask the
same one. The filter stands beside the history walk, not in it: whom a commit is by
goes through the mailmap, which reads a repository, and the walk below it reads
objects alone. The walk itself decides what the commit graph can answer: dates, paths
and the number of parents.

A search in a diff's contents and a filter by status each take the changes a
comparison made and leave fewer, so any comparison can be searched: two trees, the
index, the working tree. The caller keeps git's order: renames, search, status.

Each ignore, attribute and sparse rule level owns one Sweep Set and its cache.
Results preserve rule order and negation. Matching a level collects matching
indices under that level's lock. This makes matching proportional to candidates
rather than scanning every pattern, while small levels still pay construction
and cache costs. Long includeIf patterns use checked sizing and an allocated
fallback instead of truncating bounded scratch. Shared pathspec consumers and
line-diff parsing use one grammar each.

An `attr:` item of a pathspec is answered by a `Reader` the pathspec carries.
The pattern is asked first, so attributes are read only for the paths it names,
and a pathspec without such an item makes no call and takes no lock. For the
index git asks the attributes first, which shows in one place: `attr:` of a
file's mode makes git end for any missing file, and here only for a named one. Who parses
for a command says where its paths come from (`Repository.PathspecUse`), as git
reads the index's `.gitattributes` behind the working tree's for some commands
and not for those over commits; an archive answers from the tree it archives.
One reader serves one operation and keeps what it has read.

Warp owns checksums and DEFLATE compression and decoding, including loose
objects, packs, binary patches, archives, HTTP gzip and reftable log blocks. Whole-entry
reads reuse its decoding tables; large received entries use its bounded reader. LFS zstd decoding also uses Warp: a frame that declares a window past 512 MiB is
refused, and memory is taken for no more of it than the reader of the answer accepts. Parallax owns the grammar of a hunk: relic reads a patch's file headers,
extended lines and binary patches, and gives the text after them to
`parallax.patch.scanHunk` in git's dialect, which ends a hunk where its counts do and
measures the context around its changes without allocating; applying walks a hunk's
lines with `HunkLines`. Relic copies no dependency's implementation and publishes no
compatibility wrapper. Conduit owns child termination states, and relic shows its
`Term`. Allocation contracts exercise lifecycle failures using Shakedown's
NoResize allocator, which keeps the count of allocations the same from run to run.

## Cost and validation

Received pack protection uses one token per publication and a bounded lifetime,
so collection safety does not require retaining all historical packs. Cursor
history costs space proportional to pages and guarantees cycle detection.
Expression work limits bound worst-case matching independently of input intent.
Native process buffers are allocated once. An exclusive stream borrow changes
two I/O bindings without allocating; round-trip benchmarks keep startup outside
the measured operation and validate the returned bytes. Rule sets trade per-level
construction and cache memory for cheaper repeated
queries; both construction and matching are benchmarked.

Contract tests exercise publication failure, cancellation, pagination, parser
semantics, ownership and allocation failures. Benchmarks live in bench and compile
in CI; timing is measured separately in ReleaseFast with interleaved comparisons
against the previous main. CI owns platform and complete-suite verification.

A generated comparison (src/testing/compare.zig) holds the operations that
write the working tree, the index and the refs to git's own. A repository is
drawn, for each of six paths what HEAD, the other branch, the index and the
disk have there, with the settings they are read by, and made twice; git runs
an operation in one and relic in the other, and both are read by git after.
Bytes, modes, index entries, refs, logs, operation state and success against
refusal agree, or the difference is one of a short list the README states.
Where git itself loses a content nobody gave up, relic may refuse to write over
it, or differ at that path alone. What an operation may give up without force,
as a removal the file of a path in conflict, it takes only where git took it.
One rule asks git nothing: no content disappears without force, so each
content there before is in a file after, or in an object something still
names. The same rule holds with git repacking and moving refs between two
calls on an open repository, and with a fault or a cancel at a step of the
operation, after which a retry, an abort or a hard reset goes through.

Working-tree merges group the index with their tree or commit inputs; the
index remains borrowed and the caller owns publication. Reset groups its target
index/tree and overwrite policy in Options. Neither operation moves HEAD;
sequencer.resetMerge owns HEAD/ORIG_HEAD publication and its ResetOptions carry
the ref identity and optional refusal diagnostics. The same merge and reset
engines preserve unrelated working-tree edits and refuse destructive overwrites.

Unified diff borrows its object database and one Change through UnifiedInputs,
then receives the output writer and formatting options. Blame identifies a file
with Inputs (commit and path, and a buffer where the version blamed is one no
commit has); patch-id tree comparisons use the same TreeInputs
as diff.tree. These input groups leave formatting and attribution policy in
the existing engines and preserve the writer-before-options call order.

A buffer is a version of its own in blame's walk, the first one taken: its
parents are the commit it was made from and those a merge in progress brings, so
every option means for it what it means for a commit. Its own lines name no
commit rather than a made-up one. worktree.blame reads the file, the index and
MERGE_HEAD and calls the same function; blame itself reads no working tree.
Lines under suspicion are held in runs, as git holds them, because what is moved
or copied is looked for a run at a time: two runs that come to stand side by side
stay two, or a block would be found that git does not find. Moves and copies are
one search, over one file or many. The reverse blame is the same walk with
children in the parents' place, the commits taken oldest first.

A graph is given all its commits before it draws one, where git's is fed by the
walk and asks the walk what comes next: how a commit is drawn depends on which
parents come at all and on the two commits after it. So pretty.graph reads no
repository, and any list of commits in topological order can be drawn. It writes
an entry and what is below it, already formatted, beside its lines; the formats
and the diff know nothing of it. Joining commits over the ones a pathspec leaves
out is the walk's, Walk.rewrite_parents, as git's is.

How much of a history some paths leave is one choice, Walk.history, and not
git's flags, of which each implies others: the simplified merges come joined and
in topological order because nothing else has a meaning. Which merge parents add
nothing is asked of the history as it is simplified so far, in memory, and a
merge is compared with each parent once, while it is walked.

A line log is rev_walk's, because it walks commits, and it writes nothing: each
entry has the commit's changes and the lines as that commit has them, and
diff.unified takes both. The lines are an input of the patch, not an option,
because they belong to one file of one commit. Which lines changed is always
decided by git's plain comparison; the options a patch is written with may leave
it without a hunk, never without its commit. The ranges -L names are read,
ordered and joined in diff.line_range, for blame and the log alike.

A switch is one function, commit.switching.to, over parts others use too. The
move of HEAD with its log line, its hooks and the end of what was under way is
repo/switched.zig's, which bisect calls after its own move of the tree. Merging
is no second way through the tree: the changes go into an autostash, the plain
switch is made again, and the stash is applied with the switch's labels while
HEAD still names the old commit. So a killed switch leaves the work under a ref,
and one that fails after the files moved finishes the move of HEAD and lists the
stash.

What starts a hunk is said once, in Options.grouping, and every reader of a line
diff takes it from there: the patch, its counts, the lines as values. The counts
leave out function_context alone, as git's do. diff.check takes none of these
options, because git's check looks at every added line whatever the patch beside
it leaves out; it answers with values, and Report.write makes git's text of them.

Pack storage operations group borrowed input identities and policy separately
from output writers. Writer.open owns file handles until deinit(io); a nullable
OpenInputs count selects header patching at finish, while openStream requires a
known count before output begins. Index/reverse-index options retain the same
checksums, entry order and durability policy. Indexpack Inputs borrow the receive
directory and input reader; Result still owns its keep token through publication.
A received pack passes through one buffer: what is read out of it is written,
hashed and summed for its entry before the buffer moves, as git's index-pack does,
so nothing is read back for a checksum. Options.stream says whether the stream ends
with the pack; where it does not, the reader keeps what follows the trailer.

A merge's line algorithm is replaced whole, minimal with it, however it is named:
-X patience and -X histogram as much as diff-algorithm= and a configured value, as
git's DIFF_WITH_ALG clears the whole algorithm mask. Durability tests
count logical directory barriers exactly, accounting for Airlock's Linux O_PATH
EBADF/reopen recovery through its published getfl and sync_dir seam calls.

Local receivePush owns the copied pack's keep token before publication and
retains it through every atomic or per-ref transaction and shallow update.
Transaction cleanup precedes token release on success, failure and cancellation;
cancellation remains an operation error rather than a successful refusal report.
Concurrent Git collection cannot remove the received object closure before refs
make it reachable. Tokens own their directory handle independently of the writer.

Local-push retention adds constant marker work per received pack: one token
acquisition and one release after ref publication, independent of the object
count or number of refs. The local_push benchmark measures a three-object pack
and its ref publication through shakedown.bench; its smoke checks the accepted
report, exact fixture object count and final ref. Shared filesystem contention
belongs in paired-run spread, while token lifetime is a deterministic contract.
