//! `git fetch`: bring a remote's refs and the objects under them, and keep
//! them where the refspecs say.
//!
//! The refs to take are decided the way git's `get_ref_map` decides them.
//! Refspecs the caller names are taken as given and all of them are for
//! merging; with none, the remote's configured refspecs are, and the refs
//! the current branch's `branch.<name>.merge` names are the ones marked for
//! merging; a remote with neither gives its `HEAD`. Tags follow: a remote
//! tag is taken when this repository does not have it and it points at
//! something the fetch brings or already has, which is checked again once
//! the pack is in. `--tags`, as `TagMode.all`, takes every tag.
//!
//! Each ref is then updated under its own lock, with git's rules and git's
//! reflog message: a new ref is stored, a descendant fast-forwards, a
//! rewritten history needs `+` or `force`, and a tag that already exists
//! with another value is left alone unless forced. A branch checked out in
//! a working tree is never fetched into. `FETCH_HEAD` is written in git's
//! exact format, the refs for merging first. With `prune`, remote-tracking
//! refs whose source is gone are deleted first, with their logs.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const gitdate = @import("../text.zig").date;
const httpsettings_mod = @import("../wire.zig").http_settings;
const keep_mod = @import("../odb/keep.zig");
const odb_mod = @import("../odb/odb.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aegis = @import("aegis");
const assert = aegis.assert;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const head_mod = @import("../repo/head.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const repo_mod = @import("../repo/repo.zig");
const pack = @import("../odb/pack.zig");
const rev_walk = @import("../walk/walk.zig");
const submodule = @import("../submodule/submodule.zig");
const sub_changes = @import("../submodule/changes.zig");
const lent_runner = @import("../submodule/lent_runner.zig");
const fetch_pack = @import("../wire.zig").fetch_pack;
const glob = @import("../text.zig").glob;
const rev_parse = @import("../repo/rev_parse.zig");
const shallow_mod = @import("../walk/shallow.zig");
const rev_index = @import("../odb/rev_index.zig");
const partial = @import("partial.zig");
const config_mod = @import("../config/config.zig");
const refspec_mod = @import("../wire.zig").refspec;
const ref_names = @import("../names.zig").ref;
const remote_mod = @import("../wire.zig").remote;
const url_mod = @import("../wire.zig").url;
const Means = @import("transport.zig").Means;
const protocol = @import("../wire.zig").protocol;
const transport = @import("transport.zig");
const bundle_uri = @import("bundle/uri.zig");
const object_walk = @import("../walk/object/walk.zig");
const index_pack = @import("../odb/index_pack.zig");
const progress_mod = @import("../report.zig").progress;
const credential = @import("../wire.zig").credential;
const auth = @import("../wire.zig").auth;
const connection = @import("../wire.zig").connection;
const warning = @import("../report.zig").warning;
const fsck = @import("../object/fsck.zig");
const promisors = @import("../wire.zig").promisors;
const accelerators = @import("../maintenance/maintenance.zig");
const maintenance_mod = @import("../maintenance/run.zig");
const alternate_refs = @import("alternate_refs.zig");
const connected = @import("connected.zig");
const Apart = @import("apart.zig").Apart;
const hooks_mod = @import("../hooks.zig");

const Oid = hash.Oid;
const Refspec = refspec_mod.Refspec;
const Repository = repo_mod.Repository;

/// Errors from a fetch.
pub const Error = error{
    /// A refspec the caller named that git would refuse.
    InvalidRefspec,
    /// `fetch.followRemoteHEAD` is set with no value, which git refuses.
    FollowRemoteHeadWithoutValue,
    /// A refspec names a ref the remote does not have.
    RemoteRefNotFound,
    /// Two remote refs would be kept in the same local ref.
    ConflictingRefspecs,
    /// A ref to be updated is the branch a working tree has checked out.
    /// git refuses this too, because the working tree would no longer match
    /// its branch. `Options.update_head_ok` allows it.
    WouldUpdateCheckedOutBranch,
    /// `unshallow` asked of a repository that is not shallow, which git
    /// refuses as making no sense.
    NotShallow,
    /// A filter asked of a remote that is not the repository's promisor:
    /// the objects it would leave out would be missing, not promised.
    NotAPromisorRemote,
    /// An object below a fetched ref is not in the repository after the
    /// pack arrived. `Outcome` is not returned; `Options.missing` names it.
    MissingObject,
    /// A negotiation tip names an object this repository does not have:
    /// git's "the object <name> does not exist".
    NegotiationTipMissing,
    /// `fetch.negotiationAlgorithm` names none git knows: git's "unknown
    /// fetch negotiation algorithm".
    UnknownNegotiationAlgorithm,
    /// `all` with remotes named: git's "fetch --all does not take a
    /// repository argument".
    AllTakesNoRemote,
    /// Of several names, one is neither a remote nor a group: git's "no
    /// such remote or remote group".
    NoSuchRemoteOrGroup,
    /// A negotiation alone asked with no tips to restrict it to: git's
    /// "--negotiate-only needs one or more --negotiation-restrict=*".
    NegotiationRestrictNeeded,
    /// A gitlink of the index whose directory holds something but no
    /// repository, which a fetch going into the submodules cannot reach:
    /// git's "Could not access submodule". Kept in `Outcome.submodules`.
    SubmoduleNotAccessible,
} || head_mod.CheckedOutError || sub_changes.Error || alternate_refs.Error || partial.FilterError || transport.Error || remote_mod.Error || refs_mod.TransactionError || hooks_mod.InitError || object_walk.Error || fsck.LoadError || config_mod.Config.SetError ||
    rev_walk.Error || fs.AtomicWriteError || Io.Dir.OpenError || shallow_mod.Error;

/// How a fetch runs.
pub const Options = struct {
    /// Refspecs, as on git's command line. Empty takes the remote's
    /// configured ones.
    refspecs: []const []const u8 = &.{},
    /// What happens to tags: `null` takes the remote's `tagOpt`.
    tags: ?remote_mod.TagMode = null,
    /// Delete remote-tracking refs whose source is gone: `null` takes
    /// `remote.<name>.prune`, then `fetch.prune`.
    prune: ?bool = null,
    /// Prune tags too, fetching every tag to know which are gone.
    prune_tags: ?bool = null,
    /// Update refs even where the new value does not descend from the old,
    /// and tags that already exist.
    force: bool = false,
    /// Allow updating a branch a working tree has checked out.
    update_head_ok: bool = false,
    /// Write `FETCH_HEAD`.
    write_fetch_head: bool = true,
    /// `--prefetch`: every refspec's destination moved under
    /// `refs/prefetch/` and forced, one without a destination or fetching
    /// a tag left out, and the remote's `HEAD` not fetched in place of
    /// none: git's `filter_prefetch_refspec`, for `maintenance`.
    prefetch: bool = false,
    /// Add to `FETCH_HEAD` rather than replace it.
    append: bool = false,
    /// Update every ref or none, the pruned ones among them: one
    /// transaction instead of one per ref. When an update is refused no
    /// ref is written or deleted, `refs/remotes/<name>/HEAD` neither,
    /// `FETCH_HEAD` is left empty (as it was under `append`) and no
    /// submodule is gone into, as git leaves them.
    atomic: bool = false,
    /// Who the reflog entries are written as, and when. relic reads no
    /// clock and no identity.
    who: object.Signature,
    /// The hooks to run, or `null` for none: `reference-transaction`, told of
    /// the refs pruned in one transaction, of those written in another, or
    /// of both in one when `atomic`, and of `refs/remotes/<name>/HEAD`, as
    /// `git fetch` tells it. A submodule gone into runs its own, with the
    /// same permission and options.
    hooks: ?*hooks_mod.Runner,
    /// The text before `: <what happened>` in each reflog entry. `null`
    /// writes `fetch <remote>` followed by the refspecs, which is what
    /// `git fetch <remote> <refspecs>` writes.
    reflog_action: ?[]const u8 = null,
    /// `--depth`: the history from each fetched tip cut to this many
    /// commits, the boundary written to `.git/shallow`.
    depth: ?u32 = null,
    /// `--deepen`: the boundary moved this many commits further back.
    deepen: ?u32 = null,
    /// `--shallow-since`: the history cut at commits older than this.
    shallow_since: ?Io.Timestamp = null,
    /// `--shallow-exclude`: the history cut where these refs of the
    /// remote's reach.
    shallow_exclude: []const []const u8 = &.{},
    /// `--unshallow`: the whole history, and no boundary.
    unshallow: bool = false,
    /// `--update-shallow`: from a shallow remote, take the refs whose
    /// history ends at its boundary, and that boundary into
    /// `.git/shallow`. Without it those refs are left, and each is a
    /// warning, as git leaves and warns.
    update_shallow: bool = false,
    /// `--negotiation-restrict`: the only refs (a name, or a pattern
    /// over every ref) whose history a fetch offers as haves; `null` takes
    /// `remote.<name>.negotiationRestrict`, and none of either offers
    /// every ref's.
    negotiation_restrict: ?[]const []const u8 = null,
    /// `--negotiation-include`: refs whose objects are offered whatever
    /// the negotiator chooses; `null` takes
    /// `remote.<name>.negotiationInclude`.
    negotiation_include: ?[]const []const u8 = null,
    /// `--server-option`s, sent with every protocol v2 request; `null`
    /// takes `remote.<name>.serverOption`, as git does.
    server_options: ?[]const []const u8 = null,
    /// Whether the commit graph is written after the fetch; `null` takes
    /// `fetch.writeCommitGraph`.
    write_commit_graph: ?bool = null,
    /// `--[no-]recurse-submodules[=on-demand]`: whether the fetch goes on
    /// into the submodules, each fetching its default remote as git's
    /// `fetch_submodules` has it. `null` takes `fetch.recurseSubmodules` or
    /// `submodule.recurse`, whichever is set later, then `.gitmodules`'
    /// `fetch.recurseSubmodules`; none of them leaves each submodule to its
    /// `fetchRecurseSubmodules`, else `recurse_submodules_default`.
    recurse_submodules: ?sub_changes.Recurse = null,
    /// git's `--recurse-submodules-default`: what a submodule that says
    /// nothing does. `on_demand`, git's: only one whose commits the fetched
    /// history records and the submodule lacks. A submodule's own fetch is
    /// handed what its parent chose for it.
    recurse_submodules_default: sub_changes.Recurse = .on_demand,
    /// `--jobs`: how many submodules are fetched at once; `null` takes
    /// `submodule.fetchJobs`, else `fetch.parallel`. Several at once run
    /// without `progress` and `prompt`, which are the caller's task's.
    submodule_jobs: ?u32 = null,
    /// `--keep`: what came is kept as a pack, however few its objects;
    /// otherwise a pack of fewer than `fetch.unpackLimit` objects
    /// (`transfer.unpackLimit`, git's 100) is stored loose, as git's
    /// `unpack-objects` stores it.
    keep: bool = false,
    /// `--filter`, for a partial clone's promisor remote; `null` takes
    /// `remote.<name>.partialclonefilter`, as git does.
    filter: ?[]const u8 = null,
    /// What the remote is reached with: the permission to run programs,
    /// which an ssh remote and a credential helper need, and the network,
    /// which an `http(s)` or `git://` remote needs (`transport.Means`).
    means: Means,
    /// What stands in for a terminal when an HTTP server asks for a
    /// credential no helper has. Without one nothing is asked, and
    /// askpass runs only when it says so.
    /// The proxy for an HTTP remote, over the one the configuration and
    /// the environment choose.
    proxy: httpsettings_mod.Proxy = .auto,
    prompt: ?credential.Prompt = null,
    /// Filled in, when the operation fails for want of a credential, with
    /// what a person needs to put it right: see `auth.Failure`.
    auth_failure: ?*auth.Failure = null,
    /// Where the last thing said about a failure to reach the remote is kept,
    /// for a message beside the error: see `transport.Options.message`.
    message: ?*connection.Message = null,
    /// The most the remote may say in one message:
    /// `transport.Options.max_message_bytes`.
    max_message_bytes: aegis.units.Bytes(u64) = connection.default_max_message_bytes,
    /// Where what git would print as a warning goes, as values: see
    /// `warning.Warnings`.
    warnings: ?*warning.Warnings = null,
    progress: ?progress_mod.Progress = null,
    /// Whether received objects are checked as git's `index-pack --strict`
    /// checks them, with `fetch.fsck.*`: `null` takes `fetch.fsckObjects`,
    /// or `transfer.fsckObjects`. Neither set, they are still checked,
    /// with git's levels and a path naming `.git` refused (`fsck.baseline`);
    /// `false` checks nothing, as git does not.
    check_objects: ?bool = null,
    /// Where the object behind `error.MissingObject` is written.
    missing: ?*Oid = null,
    /// Whether the person named this remote themselves:
    /// `transport.Options.from_user`.
    /// A submodule's clone and fetch pass false, so a `.gitmodules` cannot
    /// reach a repository on this machine unless `protocol.file.allow` says
    /// it may.
    from_user: ?bool = null,
};

/// One ref a fetch looked at.
pub const Update = struct {
    /// The ref on the remote.
    remote_ref: []const u8,
    /// Where it is kept here.
    local_ref: []const u8,
    old: ?Oid,
    new: Oid,
    result: Result,

    /// What happened to the ref.
    pub const Result = enum {
        /// The ref did not exist and now does.
        created,
        /// The new value descends from the old one.
        fast_forward,
        /// It did not, and the update was forced.
        forced,
        /// A tag that already existed was moved, forced.
        tag_updated,
        /// Nothing to do.
        up_to_date,
        /// The new value does not descend from the old, and nothing forced
        /// it. git leaves the ref and fails the fetch.
        rejected_non_fast_forward,
        /// A tag that already exists here with another value.
        rejected_would_clobber_tag,
        /// Its history ends at the remote's shallow boundary, and the
        /// fetch did not ask to take that boundary on. git leaves the ref,
        /// warns, and does not fail the fetch.
        rejected_shallow,
        /// It was to be written and could not be: its name in conflict with
        /// another ref's, its lock held, or its value moved since it was
        /// read. git's "unable to update local ref", which fails the fetch
        /// and leaves every other ref written.
        not_written,
    };

    /// Whether the ref was left alone because updating it was refused.
    pub fn rejected(u: Update) bool {
        return switch (u.result) {
            .rejected_non_fast_forward, .rejected_would_clobber_tag, .not_written => true,
            .created, .fast_forward, .forced, .tag_updated, .up_to_date, .rejected_shallow => false,
        };
    }
};

/// One line of `FETCH_HEAD`.
pub const HeadEntry = struct {
    oid: Oid,
    for_merge: bool,
    /// `branch 'main' of <url>` and the like: everything after the second
    /// tab.
    description: []const u8,
};

/// What a fetch did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// What was decided for each ref. An atomic fetch with one refused
    /// (`anyRejected`) wrote none of them.
    updates: []const Update,
    /// Remote-tracking refs deleted because their source is gone.
    pruned: []const []const u8,
    /// The lines of `FETCH_HEAD` that are this fetch's.
    fetch_head: []const HeadEntry,
    /// The pack that came and is kept, or `null` when nothing new was
    /// needed or what came was stored loose; `objects` counts it either way.
    pack: ?Oid,
    objects: u32,
    /// The submodules the fetch went into, and theirs, in the order it
    /// went: git's "Fetching submodule <path>".
    submodules: []const SubmoduleFetch = &.{},

    /// Release everything.
    pub fn deinit(outcome: *Outcome) void {
        outcome.arena.deinit();
        outcome.* = undefined;
    }

    /// Whether any update was refused — git's exit status of 1.
    pub fn anyRejected(outcome: *const Outcome) bool {
        for (outcome.updates) |u| {
            if (u.rejected()) return true;
        }
        return false;
    }

    /// Whether a submodule's fetch failed: git's "Errors during submodule
    /// fetch", and its exit status of 1.
    pub fn anySubmoduleFailed(outcome: *const Outcome) bool {
        for (outcome.submodules) |s| if (s.failed != null or s.rejected) return true;
        return false;
    }
};

/// One submodule a fetch went into.
pub const SubmoduleFetch = struct {
    /// From the top of the fetch, through the submodules above it.
    path: []const u8,
    name: []const u8,
    /// Why its fetch failed, or `null`.
    failed: ?Error = null,
    /// Whether its fetch refused an update, `Outcome.anyRejected` there.
    rejected: bool = false,
};

const HeadStatus = enum { merge, not_for_merge, ignore };

/// One entry of the ref map: a remote ref, and where it goes.
const MapEntry = struct {
    name: []const u8,
    oid: Oid,
    /// The local ref it is kept in, when it is kept.
    dst: ?[]const u8,
    force: bool,
    status: HeadStatus,
    /// Its history ends at the remote's boundary, which was not taken.
    rejected_shallow: bool = false,
};

fn reflogAction(arena: Allocator, remote_name: []const u8, options: Options) Allocator.Error![]const u8 {
    return options.reflog_action orelse blk: {
        var text: std.ArrayList(u8) = .empty;
        try text.print(arena, "fetch {s}", .{remote_name});
        for (options.refspecs) |spec| try text.print(arena, " {s}", .{spec});
        break :blk text.items;
    };
}

const FilterSelection = struct { auto: bool, spec: ?[]const u8 };

fn selectFilter(arena: Allocator, config: *const config_mod.Config, explicit: ?[]const u8, promisor: bool, remote_name: ?[]const u8) Error!FilterSelection {
    var auto_filter = false;
    const filter_spec: ?[]const u8 = blk: {
        const spec = explicit orelse if (promisor) configured: {
            const key = try arena.print("remote.{s}.partialclonefilter", .{remote_name.?});
            const raw = config.get(key) orelse break :configured null;
            break :configured try arena.dupe(u8, raw);
        } else null;
        const text = spec orelse break :blk null;
        if (!promisor) return error.NotAPromisorRemote;
        if (std.mem.eql(u8, text, "auto")) {
            auto_filter = true;
            break :blk null;
        }
        break :blk try partial.normalize(arena, text);
    };
    return .{ .auto = auto_filter, .spec = filter_spec };
}

/// Fetch from `remote_name`, a configured remote or a URL, into `repo`.
pub fn fetch(gpa: Allocator, io: Io, repo: *Repository, remote_name: []const u8, options: Options) Self.Error!Outcome {
    return durability.toEnd(repo.refStore(), fetchSteps, .{ gpa, io, repo, remote_name, options });
}

fn fetchSteps(gpa: Allocator, io: Io, repo: *Repository, remote_name: []const u8, options: Options) Self.Error!Outcome {
    const deepen = try deepenRequest(repo, options);
    try takeBundleUri(gpa, io, repo, options);

    var outcome: Outcome = .{
        .arena = .init(gpa),
        .updates = &.{},
        .pruned = &.{},
        .fetch_head = &.{},
        .pack = null,
        .objects = 0,
    };
    errdefer outcome.arena.deinit();
    const arena = outcome.arena.allocator();

    var remote = try remote_mod.Remote.get(gpa, repo.configuration(), repo.objectFormat(), remote_name);
    defer remote.deinit();

    var to_warnings: fsck.ToWarnings = .{ .warnings = options.warnings };
    var rules = try fsck.forTransfer(gpa, io, repo.configuration(), .{ .kind = repo.objectFormat(), .scope = .fetch, .base = .of(repo.topDirectory()) }, .{ .explicit = options.check_objects, .sink = to_warnings.sink() });
    defer if (rules) |*r| r.deinit(gpa);
    const checks: ?*const fsck.Rules = if (rules) |*r| r else null;

    const rla = try reflogAction(arena, remote_name, options);
    const tags = options.tags orelse remote.tags;
    const prune = options.prune orelse remote.prune orelse false;
    const prune_tags = options.prune_tags orelse remote.prune_tags orelse false;
    var branch_config: ?remote_mod.Branch = null;
    defer if (branch_config) |*b| b.deinit();
    var asked = try askedRefspecs(arena, gpa, io, repo, &remote, options.refspecs, prune and prune_tags, &branch_config);
    if (options.prefetch) asked = try asked.prefetched(arena);

    // git's `do_set_head`: refspecs of the remote's own, none named.
    const follow: Follow = if (remote.name) |name| try followRemoteHead(repo.configuration(), name, options.warnings) else .never;
    const follow_head = asked.cli.len == 0 and asked.configured.len != 0 and follow != .never;

    // A promisor remote's packs are filtered as the clone was, and what
    // they leave out is promised rather than missing.
    const promisor = remote.name != null and (try partial.isPromisor(repo.configuration(), remote.name.?));
    // `auto` is the filter of the promisor remotes taken from the server's
    // advertisement, known once the session is open.
    const selection = try selectFilter(arena, repo.configuration(), options.filter, promisor, remote.name);
    var filter_spec = selection.spec;

    const url = remote.urls[0];
    var session = try openSession(gpa, io, repo, &remote, url, options);
    defer session.deinit(io);
    try partial.storeAdvertised(io, repo, session.promisorCreates(), session.promisorStores(), options.warnings);
    if (selection.auto) filter_spec = try promisors.autoFilter(arena, repo.configuration(), session.promisorsTaken());

    // Ask for the refs the refspecs can name, as git does.
    var remote_refs = try session.listRefs(gpa, io, try refPrefixes(arena, asked, tags != .none, follow_head));
    defer remote_refs.deinit();

    // The local refs, by name.
    var local_refs = try repo.refStore().list(gpa, io, "refs/");
    defer local_refs.deinit();
    var local = try LocalIndex.init(gpa, &local_refs);
    defer local.deinit(gpa);

    const planned = try refMap(arena, gpa, io, repo, &remote, &remote_refs, asked, tags, &local);
    const map = planned.map;
    const autotags = planned.autotags;

    // A working tree's branch is never fetched into.
    if (!options.update_head_ok) try refuseCheckedOut(arena, io, repo, map.items);

    // Prune first, as git does, so a ref that moved to a name nested
    // under a pruned one can be created. An atomic fetch prunes with its
    // updates.
    const stale: []const Stale = if (prune) try staleRefs(arena, gpa, local_refs.entries, map.items, asked.specs) else &.{};
    if (!options.atomic) try pruneStale(io, repo, stale, options.hooks);

    var boundary_change: BoundaryChange = .{ .old = repo.objectDatabase().shallow };
    defer boundary_change.release(gpa);
    errdefer boundary_change.restore(gpa, repo);
    var brought = try bringObjects(arena, gpa, io, repo, &session, &boundary_change, .{
        .map = map.items,
        .remote_refs = remote_refs.refs,
        .local = &local,
        .local_refs = local_refs.entries,
        .deepen = deepen,
        .tags = tags,
        .autotags = autotags,
        .filter = filter_spec,
        .checks = checks,
        .promisor = promisor,
        .options = options,
        .remote = &remote,
    });
    defer brought.deinit(io);
    const backfill = brought.backfill;

    // The refs, in git's order: those for merging first.
    const plan = try planUpdates(arena, gpa, io, repo, .{ map.items, backfill }, try url_mod.anonymize(arena, url), rla, options, &local);
    const written = try writeRefs(io, repo, plan.pending, options, plan.updates, stale);
    const fetch_head: []const HeadEntry = if (written) plan.fetch_head else &.{};

    if (follow_head and written) try setRemoteHead(gpa, io, repo, &remote, remote_refs.refs, follow, options);

    if (options.write_fetch_head) try writeFetchHead(gpa, io, repo, fetch_head, options.append);
    try brought.settle(io, repo, &outcome, .{ .kept = options.keep or promisor or (checks != null and checks.?.strict), .warnings = options.warnings });
    try brought.finish(io, options.warnings);

    if (options.write_commit_graph orelse try repo.configuration().getBool("fetch.writecommitgraph", false)) try writeCommitGraph(gpa, io, repo, options.warnings);
    outcome.updates = plan.updates;
    outcome.fetch_head = fetch_head;
    if (!written) return outcome;
    outcome.pruned = try staleNames(arena, stale);
    outcome.submodules = try fetchSubmodules(arena, gpa, io, repo, .{ .tips = try fetchedTips(arena, map.items, &local), .hidden = try refTips(arena, local_refs.entries), .warnings = options.warnings }, options);
    return outcome;
}

/// git's fetch takes `fetch.bundleURI`'s bundles first, whatever it
/// fetches after, and warns when they fail.
fn takeBundleUri(gpa: Allocator, io: Io, repo: *Repository, options: Options) Error!void {
    const uri = repo.configuration().get("fetch.bundleuri") orelse return;
    const got = try bundle_uri.fetch(gpa, io, repo, uri, .{ .who = options.who, .hooks = options.hooks, .transport = .{
        .means = options.means,
        .config = repo.configuration(),
        .proxy = options.proxy,
        .prompt = options.prompt,
        .auth_failure = options.auth_failure,
        .warnings = options.warnings,
        .now = gitdate.timestamp(options.who.when_secs),
        .repository = repo,
        .who = options.who,
        .hooks = options.hooks,
        .from_user = options.from_user,
    } });
    if (got.ok) return;
    const shown = try gpa.print("{f}", .{url_mod.forMessage(uri)});
    defer gpa.free(shown);
    try warning.note(options.warnings, .{ .bundle_uri_fetch_failed = shown });
}

/// What the fetch brought, as git's `check_for_new_submodule_commits` is
/// handed it: the value of every ref fetched that is kept nowhere or
/// changes the ref it is kept in.
fn fetchedTips(arena: Allocator, map: []const MapEntry, local: *const LocalIndex) Allocator.Error![]const Oid {
    var tips: std.ArrayList(Oid) = .empty;
    for (map) |entry| {
        if (entry.dst) |dst| if (local.names.get(dst)) |old| if (old) |oid| if (oid.eql(entry.oid)) continue;
        try tips.append(arena, entry.oid);
    }
    return tips.items;
}

/// Every ref's value before the fetch: what its new history is measured
/// against.
fn refTips(arena: Allocator, refs: []const refs_mod.Named) Allocator.Error![]const Oid {
    var tips: std.ArrayList(Oid) = .empty;
    for (refs) |ref| switch (ref.target) {
        .direct => |oid| try tips.append(arena, oid),
        .symbolic => {},
    };
    return tips.items;
}

/// `recurse_submodules`, else the later of `fetch.recurseSubmodules` and
/// `submodule.recurse`, as git's configuration callback leaves it.
fn recursion(config: *const config_mod.Config, explicit: ?sub_changes.Recurse) Error!?sub_changes.Recurse {
    if (explicit) |r| return r;
    var found: ?sub_changes.Recurse = null;
    var it = config.iterate(&.{ "fetch.recursesubmodules", "submodule.recurse" });
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.section, "submodule")) {
            const on = config_mod.parseBool(entry.value orelse "true") catch return error.MalformedValue;
            found = if (on) .on else .off;
        } else found = try sub_changes.parseRecurse(entry.value);
    }
    return found;
}

/// One submodule's part of `fetchSubmodules`: its repository, and what
/// its fetches did.
const SubmoduleRun = struct {
    task: sub_changes.FetchTask,
    repo: ?Repository,
    /// The submodule's own hooks, where the fetch runs any.
    runner: ?hooks_mod.Runner = null,
    apart: Apart = .{},
    outcomes: [2]?Outcome = .{ null, null },
    failed: ?Error = null,

    fn deinit(run: *SubmoduleRun, io: Io) void {
        if (run.runner) |*r| r.deinit();
        if (run.repo) |*r| r.deinit(io);
        for (&run.outcomes) |*o| if (o.*) |*outcome| outcome.deinit();
        run.apart.deinit();
    }

    /// The first failure is the one kept, as git names the submodule once.
    fn fail(run: *SubmoduleRun, err: Error) void {
        if (run.failed == null) run.failed = err;
    }

    /// Whether either pass refused an update.
    fn anyRejected(run: *const SubmoduleRun) bool {
        for (&run.outcomes) |*o| if (o.*) |*outcome| if (outcome.anyRejected()) return true;
        return false;
    }

    /// A submodule's fetch that met a cancel stops the others: it is
    /// returned.
    fn canceled(run: *const SubmoduleRun) Io.Cancelable!void {
        if (run.failed) |err| if (err == error.Canceled) return error.Canceled;
    }
};

/// git's `fetch_submodules`: each submodule `sub_changes.planFetch`
/// chooses fetched from its default remote as `options` and its own
/// recursion say, `plan.jobs` at once; then, for one still without a
/// commit the fetched history records, those commits asked for by name.
/// A submodule's failure is kept with it, and the fetch goes on; a cancel
/// is returned.
fn fetchSubmodules(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, range: sub_changes.Range, options: Options) Error![]const SubmoduleFetch {
    const explicit = try recursion(repo.configuration(), options.recurse_submodules);
    if (explicit == .off) return &.{};
    const plan = try sub_changes.planFetch(arena, gpa, io, repo, .{ .range = range, .explicit = explicit, .default = options.recurse_submodules_default, .jobs = options.submodule_jobs });
    for (plan.missing) |m| {
        var hex: [hash.max_hex_len]u8 = undefined;
        try warning.note(options.warnings, .{ .submodule_not_accessible = .{ .path = m.path, .commit = m.commit.hex(&hex) } });
    }
    var out: std.ArrayList(SubmoduleFetch) = .empty;
    for (plan.inaccessible) |path| try out.append(arena, .{ .path = path, .name = path, .failed = error.SubmoduleNotAccessible });

    const runs = try gpa.alloc(SubmoduleRun, plan.tasks.len);
    defer gpa.free(runs);
    for (plan.tasks, runs) |task, *run| run.* = .{ .task = task, .repo = null };
    defer for (runs) |*run| run.deinit(io);
    // Each opened here, on this task: the superproject's handle is read by
    // one task at a time.
    for (runs) |*run| run.repo = try submodule.openRepository(gpa, io, repo, .{ .path = run.task.path, .name = run.task.name }, null);
    for (runs) |*run| if (run.repo) |*sub| {
        run.runner = try lent_runner.ownRunner(io, sub, options.hooks);
    };
    const child: Options = .{
        .who = options.who,
        // `fetchSubmodule` gives each its own.
        .hooks = null,
        .prune = options.prune,
        .prune_tags = options.prune_tags,
        .force = options.force,
        .update_head_ok = options.update_head_ok,
        .keep = options.keep,
        .tags = options.tags,
        .write_fetch_head = options.write_fetch_head,
        .recurse_submodules = plan.explicit,
        .means = options.means,
        .proxy = options.proxy,
        .prompt = options.prompt,
        .auth_failure = options.auth_failure,
        .warnings = options.warnings,
        .progress = options.progress,
        .check_objects = options.check_objects,
        .from_user = options.from_user,
    };
    try runSubmoduleFetches(gpa, io, runs, plan.jobs, child, 0);
    try runSubmoduleFetches(gpa, io, runs, plan.jobs, child, 1);
    for (runs) |*run| {
        try lent_runner.takeOutput(&run.runner, options.hooks);
        try out.append(arena, .{ .path = try arena.dupe(u8, run.task.path), .name = try arena.dupe(u8, run.task.name), .failed = run.failed, .rejected = run.anyRejected() });
        for (run.outcomes) |maybe| if (maybe) |o| for (o.submodules) |nested| try out.append(arena, .{
            .path = try arena.print("{s}/{s}", .{ run.task.path, nested.path }),
            .name = try arena.dupe(u8, nested.name),
            .failed = nested.failed,
            .rejected = nested.rejected,
        });
    }
    return out.items;
}

/// One pass of `fetchSubmodules` over `runs`, `jobs` at once: the default
/// remote's configured refspecs first, then (`pass` 1) the commits a
/// submodule still lacks.
fn runSubmoduleFetches(gpa: Allocator, io: Io, runs: []SubmoduleRun, jobs: u32, options: Options, pass: u1) Error!void {
    if (jobs > 1 and runs.len > 1) {
        var group: Io.Group = .init;
        defer group.cancel(io);
        var next: usize = 0;
        while (next < runs.len) {
            const end = @min(runs.len, next + jobs);
            for (runs[next..end]) |*run| {
                const apart = try run.apart.options(gpa, options);
                group.concurrent(io, fetchSubmodule, .{ gpa, io, run, apart, pass }) catch fetchSubmodule(gpa, io, run, options, pass);
            }
            try group.await(io);
            // A submodule fetched on this task, as the Io ran no task
            // beside it, met the caller's cancel: the rest are not fetched.
            for (runs[next..end]) |*run| try run.canceled();
            next = end;
        }
        for (runs) |*run| try run.apart.merge(options);
    } else for (runs) |*run| {
        fetchSubmodule(gpa, io, run, options, pass);
        try run.canceled();
    }
}

fn fetchSubmodule(gpa: Allocator, io: Io, run: *SubmoduleRun, options: Options, pass: u1) void {
    const sub = if (run.repo) |*r| r else {
        if (pass == 0) run.failed = error.SubmoduleNotAccessible;
        return;
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var each = options;
    each.hooks = if (run.runner) |*runner| runner else null;
    each.recurse_submodules_default = if (pass == 0) run.task.default else .on_demand;
    if (pass == 1) {
        sub.objectDatabase().refresh(io) catch |err| return run.fail(err);
        var missing: std.ArrayList([]const u8) = .empty;
        for (run.task.wanted) |oid| {
            const header = sub.objectDatabase().readHeader(io, oid) catch |err| switch (err) {
                error.ObjectNotFound => null,
                else => |e| return run.fail(e),
            };
            if (header != null and header.?.type == .commit) continue;
            var hex: [hash.max_hex_len]u8 = undefined;
            missing.append(arena, arena.dupe(u8, oid.hex(&hex)) catch |err| return run.fail(err)) catch |err| return run.fail(err);
        }
        if (missing.items.len == 0) return;
        each.refspecs = missing.toOwnedSlice(arena) catch |err| return run.fail(err);
    }
    const remote = submodule.defaultRemote(arena, io, sub) catch |err| return run.fail(err);
    run.outcomes[pass] = fetch(gpa, io, sub, remote, each) catch |err| return run.fail(err);
}

/// What `bringObjects` brings, and what it knows to ask.
const Bringing = struct {
    map: []MapEntry,
    remote_refs: []const protocol.RemoteRef,
    local: *const LocalIndex,
    local_refs: []const refs_mod.Named,
    deepen: ?fetch_pack.Deepen,
    tags: remote_mod.TagMode,
    /// Whether a refspec that keeps refs asked for tags to follow.
    autotags: bool,
    filter: ?[]const u8,
    checks: ?*const fsck.Rules,
    promisor: bool,
    options: Options,
    remote: *const remote_mod.Remote,
};

/// One pack a fetch brought: its name, if one came, how many objects, and
/// the `.keep` that holds it until the refs name them.
const Came = struct {
    name: ?Oid = null,
    objects: u32 = 0,
    keep: ?keep_mod.Token = null,
};

/// What came: the pack, if one did, and the tags that followed in a pack
/// of their own.
const Brought = struct {
    packs: [2]Came,
    /// The packs the server named by URI, kept as the others are; their
    /// slice `uri_gpa`'s.
    uri_packs: []transport.Session.UriPack = &.{},
    uri_gpa: ?Allocator = null,
    backfill: []MapEntry,

    /// Once the refs name what came: each `.keep` gives its entry back, a
    /// release that fails a warning, as git's `transport_unlock_pack` warns.
    fn finish(b: *Brought, io: Io, warnings: ?*warning.Warnings) Allocator.Error!void {
        for (&b.packs) |*came| if (came.keep) |*t| try t.finish(io, warnings);
        for (b.uri_packs) |*p| if (p.keep) |*t| try t.finish(io, warnings);
    }

    fn deinit(b: *Brought, io: Io) void {
        for (&b.packs) |*came| if (came.keep) |*t| t.deinit(io);
        for (b.uri_packs) |*p| if (p.keep) |*t| t.deinit(io);
        if (b.uri_gpa) |g| g.free(b.uri_packs);
        b.* = undefined;
    }

    /// What came, into `outcome`, stored as git's `get_pack` decides:
    /// `unpack-objects` below the unpack limit unless `how.kept` -- `--keep`,
    /// a promisor pack, or objects checked one by one, which `index-pack`
    /// keeps. Here once the refs name what came, as for a push received.
    fn settle(b: *Brought, io: Io, repo: *Repository, outcome: *Outcome, how: struct { kept: bool, warnings: ?*warning.Warnings }) Error!void {
        outcome.pack = b.packs[0].name;
        outcome.objects = b.packs[0].objects;
        // With packs named by URI, git's `get_pack` keeps the pack.
        if (how.kept or b.uri_packs.len != 0) return;
        if (try b.unpackSmall(io, repo, .{ .limit = try unpackLimit(repo.configuration()), .warnings = how.warnings })) outcome.pack = null;
    }

    /// Each pack of fewer than `how.limit` objects stored loose
    /// (`Odb.unpackPack`), every one when the limit is zero, as git's
    /// fetch-pack reads no count then. Whether the first one was. A pack
    /// that cannot be is left as it came. Each one's `.keep` stands until
    /// its objects are stored, so nobody counts on a pack about to go.
    fn unpackSmall(b: *Brought, io: Io, repo: *Repository, how: struct { limit: u64, warnings: ?*warning.Warnings }) Error!bool {
        var first = false;
        for (&b.packs, 0..) |*came, i| {
            const name = came.name orelse continue;
            if (how.limit != 0 and came.objects >= how.limit) continue;
            repo.objectDatabase().unpackPack(io, name, .{
                .held = if (came.keep) |*t| t[0..1] else &.{},
                .warnings = how.warnings,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                // the pack still holds every object
                else => continue,
            };
            if (i == 0) first = true;
        }
        return first;
    }
};

/// git's `fetch.unpackLimit`, else `transfer.unpackLimit`, else 100; a
/// malformed one is refused, as git's `repo_config_get_int` dies on it.
fn unpackLimit(config: *const config_mod.Config) config_mod.ValueError!u64 {
    for ([_][]const u8{ "fetch.unpacklimit", "transfer.unpacklimit" }) |key| {
        const value = try config.getInt(c_int, key, -1);
        if (value >= 0) return @intCast(value);
    }
    return 100;
}

/// Bring the objects the map names that are not here yet into one new
/// pack, take the boundary the server drew in `boundary_change`, follow
/// tags, and check that everything below the fetched refs is here before
/// the new boundary is written.
fn bringObjects(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    session: *transport.Session,
    boundary_change: *BoundaryChange,
    b: Bringing,
) Error!Brought {
    const restrict = try resolveTips(arena, gpa, io, repo, b.options.negotiation_restrict orelse b.remote.negotiation_restrict, "--negotiation-restrict", b.options);
    // git's v0 takes what is common from every ref the server advertised,
    // v2 from those `ls-refs` listed.
    var advertised: ?protocol.RefList = if (session.protocolVersion()) |v| switch (v) {
        .v0, .v1 => try session.listRefs(gpa, io, &.{}),
        .v2 => null,
    } else null;
    defer if (advertised) |*list| list.deinit();
    const tips = try negotiationTips(arena, gpa, io, repo, b.local_refs, if (advertised) |list| list.refs else b.remote_refs, b.options, .{ .restrict = restrict, .deepen = b.deepen != null });
    const include = try resolveTips(arena, gpa, io, repo, b.options.negotiation_include orelse b.remote.negotiation_include, "--negotiation-include", b.options);
    // The objects: everything the map names that is not here whole.
    // Deepening asks again for what is here: its history is what is
    // wanted.
    const here: Here = .{ .known = try .of(arena, tips.known), .partial = b.promisor or partial.promisorRemote(repo.configuration()) != null };
    const had: Oid.Set = if (b.deepen != null) .empty else try objectsHad(arena, gpa, io, repo, b.map, here);
    const wants = try wantsInOrder(arena, b.remote_refs, b.map, &had);

    var opened_pack_dir = try repo.objectDatabase().openPackDirectory(io);

    defer opened_pack_dir.deinit(io);

    const pack_dir = opened_pack_dir.borrow().*;
    const boundary = try shallowList(arena, &repo.objectDatabase().shallow);
    var shallow_info: fetch_pack.ShallowInfo = .{ .gpa = gpa };
    defer shallow_info.deinit();
    // What the pack's objects name, collected as it is indexed, so that
    // whether it is connected is asked without reading it again.
    var links: index_pack.Links = .init(gpa);
    defer links.deinit();
    var fetched = try session.fetch(gpa, io, .{ .db = repo.objectDatabase(), .pack_dir = .of(pack_dir), .request = .{
        .wants = wants.oids,
        .want_names = wants.names,
        .tips = tips.ours,
        .refs = tips.known,
        .common_tips = tips.common,
        .include_tag = b.tags != .none,
        .deepen = b.deepen,
        .shallow = boundary,
        .filter = b.filter,
        .negotiation = try negotiationAlgorithm(repo.configuration()),
        .include_haves = include orelse &.{},
    } }, .{
        .warnings = b.options.warnings,
        .progress = b.options.progress,
        .receive = try receiveOptions(repo, b.checks, b.promisor, b.options.warnings, &links),
        .shallow_info = &shallow_info,
    });
    errdefer fetched.deinit(io);
    // A remote helper's import learns the values as it goes.
    takeFetchedValues(session, b.map);
    // A fetch's promisor pack names no refs; git's names none either.
    if (b.promisor) {
        if (fetched.pack) |name| try partial.writePromisor(gpa, io, repo.objectDatabase(), name, &.{});
        for (fetched.uri_packs) |p| try partial.writePromisor(gpa, io, repo.objectDatabase(), p.name, &.{});
    }

    try boundary_change.take(arena, gpa, repo, &shallow_info, session.advertisedShallow(), b.deepen != null);

    // Everything below the fetched refs is here.
    var fresh = try receivedIndex(gpa, io, repo, pack_dir, fetched.pack);
    defer if (fresh) |*index| index.deinit();
    const came: ?*const pack.Index = if (fresh) |*index| index else null;
    try checkConnected(arena, gpa, io, repo, .{
        .fresh = came,
        .links = &links,
        .map = b.map,
        // Where the boundary moves back, what a ref names had its history
        // end there until now, so all of it is walked, as git walks it.
        .here = if (b.deepen != null) .{ .known = try .of(arena, &.{}), .partial = here.partial } else here,
        .had = &had,
        .promisor = b.promisor,
        .missing = b.options.missing,
    });

    // Tags that point at what the fetch brought.
    var tag_pack: Came = .{};
    errdefer if (tag_pack.keep) |*t| t.deinit(io);
    const backfill: []MapEntry = if (b.tags == .auto and b.autotags)
        try followTags(arena, gpa, io, repo, session, pack_dir, .{
            .remote_refs = b.remote_refs,
            .local = b.local,
            .map = b.map,
            .tips = tips,
            .here = here,
            .progress = b.options.progress,
            .receive = try receiveOptions(repo, b.checks, b.promisor, b.options.warnings, null),
            .came = &tag_pack,
            .missing = b.options.missing,
        })
    else
        &.{};

    try settleRemoteRoots(arena, gpa, io, repo, .{
        .fresh = came,
        .passes = .{ b.map, backfill },
        .remote_roots = boundary_change.remote_roots,
        .old_boundary = &boundary_change.old,
        .update_shallow = b.options.update_shallow,
    });

    if (boundary_change.moved) {
        try repo.writeShallow(io);
        // `.git/shallow` says it now, whatever becomes of the refs.
        boundary_change.keep(gpa);
    }
    return .{ .packs = .{ .{ .name = fetched.pack, .objects = fetched.objects, .keep = fetched.keep }, tag_pack }, .uri_packs = fetched.uri_packs, .uri_gpa = fetched.uri_gpa, .backfill = backfill };
}

/// Which remotes a fetch of several asks for.
pub const Selection = struct {
    /// Remotes, or groups of them under `remotes.<group>`.
    names: []const []const u8 = &.{},
    /// `--all`, `--no-all`; `null` takes `fetch.all` when no name is given.
    all: ?bool = null,
};

/// git's choice of remotes for `git fetch`: with `all` (else, given no
/// name, `fetch.all`) every remote but those `remote.<name>.skipFetchAll`
/// leaves out; else each name, a group's (`remotes.<group>`, its names
/// split at blanks) standing for its remotes; one name that is neither is
/// itself, a URL, and of several such a name is refused. Each once, in
/// git's order. `arena`'s.
pub fn remotesToFetch(arena: Allocator, config: *const config_mod.Config, selection: Selection) Self.Error![]const []const u8 {
    const all = selection.all orelse if (selection.names.len == 0) try config.getBool("fetch.all", false) else false;
    var out: std.ArrayList([]const u8) = .empty;
    if (all) {
        if (selection.names.len != 0) return error.AllTakesNoRemote;
        for (try remote_mod.names(arena, config)) |name| {
            var remote = try remote_mod.Remote.get(arena, config, .sha1, name);
            defer remote.deinit();
            if (!remote.skip_default_update) try out.append(arena, name);
        }
        return out.items;
    }
    for (selection.names) |name| {
        const before = out.items.len;
        var it = config.iterate(&.{try arena.print("remotes.{s}", .{name})});
        while (it.next()) |entry| {
            var words = std.mem.tokenizeAny(u8, entry.value orelse "", " \t\n");
            while (words.next()) |word| try appendOnce(arena, &out, word);
        }
        if (out.items.len != before) continue;
        if (selection.names.len > 1 and !remote_mod.isConfigured(config, name)) return error.NoSuchRemoteOrGroup;
        try appendOnce(arena, &out, name);
    }
    return out.items;
}

fn appendOnce(arena: Allocator, list: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
    for (list.items) |have| if (std.mem.eql(u8, have, name)) return;
    try list.append(arena, name);
}

/// One remote's part of `fetchMany`: what came, or why not.
pub const Fetched = union(enum) {
    fetched: Outcome,
    failed: Self.Error,
};

/// What `fetchMany` did, remote by remote, in the order asked.
pub const Many = struct {
    pub const Error = Self.Error;

    names: []const []const u8,
    results: []Fetched,
    gpa: Allocator,

    pub fn deinit(m: *Many) void {
        for (m.results) |*r| switch (r.*) {
            .fetched => |*outcome| outcome.deinit(),
            .failed => {},
        };
        m.gpa.free(m.results);
        m.* = undefined;
    }

    /// Whether any remote failed: git's exit status.
    pub fn anyFailed(m: *const Many) bool {
        for (m.results) |r| if (r == .failed) return true;
        return false;
    }
};

/// git's `fetch_multiple`: each of `names` fetched as `fetch` fetches it,
/// `FETCH_HEAD` emptied first unless `options.append` and each remote's
/// lines added to it, the commit graph written once after them all as
/// `fetch.writeCommitGraph` says; one remote failing is noted and the rest
/// still fetched, but a cancel is returned. `jobs` at once (`null` takes
/// `fetch.parallel`, 0 is one per processor) when the `Io` runs tasks
/// beside each other, each on its own handle on the repository
/// (`Repository.openAgain`).
pub const ManyOptions = struct {
    /// How each remote is fetched.
    fetch: Options,
    /// How many at once; `null` takes `fetch.parallel`, 0 one per
    /// processor.
    jobs: ?u32 = null,
};

pub fn fetchMany(gpa: Allocator, io: Io, repo: *Repository, names: []const []const u8, many: ManyOptions) Self.Error!Many {
    const options = many.fetch;
    const jobs = many.jobs;
    const results = try gpa.alloc(Fetched, names.len);
    for (results) |*r| r.* = .{ .failed = error.Canceled };
    errdefer {
        for (results) |*r| switch (r.*) {
            .fetched => |*outcome| outcome.deinit(),
            .failed => {},
        };
        gpa.free(results);
    }
    if (!options.append and options.write_fetch_head) try writeFetchHead(gpa, io, repo, &.{}, false);
    var each = options;
    each.append = true;
    each.write_commit_graph = false;
    const configured = try repo.configuration().getInt(c_int, "fetch.parallel", 1);
    var limit: usize = jobs orelse @intCast(@max(configured, 0));
    if (limit == 0) limit = std.Thread.getCpuCount() catch 1;
    if (limit > 1 and names.len > 1) {
        const apart = try gpa.alloc(Apart, names.len);
        defer gpa.free(apart);
        for (apart) |*a| a.* = .{};
        defer for (apart) |*a| a.deinit();
        const runners = try gpa.alloc(?hooks_mod.Runner, names.len);
        defer gpa.free(runners);
        for (runners) |*r| r.* = null;
        defer for (runners) |*r| if (r.*) |*runner| runner.deinit();
        for (runners) |*r| r.* = try lent_runner.ownRunner(io, repo, options.hooks);
        var group: Io.Group = .init;
        defer group.cancel(io);
        var next: usize = 0;
        while (next < names.len) {
            const batch_end = @min(names.len, next + limit);
            for (next..batch_end) |i| {
                var own = try apart[i].options(gpa, each);
                own.hooks = if (runners[i]) |*runner| runner else null;
                group.concurrent(io, fetchOneAgain, .{ gpa, io, repo, names[i], own, &results[i] }) catch {
                    fetchOne(gpa, io, repo, names[i], each, &results[i]);
                };
            }
            try group.await(io);
            // A remote fetched on this task, as the Io ran no task beside
            // it, met the caller's cancel: the rest are not fetched.
            for (results[next..batch_end]) |r| try canceled(r);
            next = batch_end;
        }
        for (apart) |*a| try a.merge(each);
        for (runners) |*r| try lent_runner.takeOutput(r, options.hooks);
        // Each wrote the boundary it was given through a handle of its own.
        try repo.rereadShallow(io);
    } else for (names, results) |name, *result| {
        fetchOne(gpa, io, repo, name, each, result);
        try canceled(result.*);
    }
    if (options.write_commit_graph orelse try repo.configuration().getBool("fetch.writecommitgraph", false)) try writeCommitGraph(gpa, io, repo, options.warnings);
    return .{ .names = names, .results = results, .gpa = gpa };
}

/// A remote's fetch that met a cancel stops the others: it is returned.
fn canceled(result: Fetched) Io.Cancelable!void {
    switch (result) {
        .fetched => {},
        .failed => |err| if (err == error.Canceled) return error.Canceled,
    }
}

fn fetchOne(gpa: Allocator, io: Io, repo: *Repository, name: []const u8, options: Options, result: *Fetched) void {
    result.* = if (fetch(gpa, io, repo, name, options)) |outcome| .{ .fetched = outcome } else |err| .{ .failed = err };
}

/// `fetchOne` beside the others, on a handle of its own.
fn fetchOneAgain(gpa: Allocator, io: Io, repo: *Repository, name: []const u8, options: Options, result: *Fetched) void {
    var again = repo.openAgain(io) catch |err| {
        result.* = .{ .failed = err };
        return;
    };
    defer again.deinit(io);
    fetchOne(gpa, io, &again, name, options, result);
}

/// git's `git fetch --negotiate-only`: the history from
/// `options.negotiation_restrict` (else `remote.<name>.negotiationRestrict`),
/// with `negotiation_include`, offered to the remote under protocol v2
/// until it has said which of it it has; nothing is fetched and nothing
/// here changes. The commits it acknowledged, the caller's, as `git push`
/// asks for them under `push.negotiate`.
pub fn negotiateOnly(gpa: Allocator, io: Io, repo: *Repository, remote_name: []const u8, options: Options) Self.Error![]Oid {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var remote = try remote_mod.Remote.get(gpa, repo.configuration(), repo.objectFormat(), remote_name);
    defer remote.deinit();
    const restrict_names = options.negotiation_restrict orelse remote.negotiation_restrict;
    if (restrict_names.len == 0) return error.NegotiationRestrictNeeded;
    const restrict = try resolveTips(arena, gpa, io, repo, restrict_names, "--negotiation-restrict", options);
    const include = try resolveTips(arena, gpa, io, repo, options.negotiation_include orelse remote.negotiation_include, "--negotiation-include", options);
    var session = try openSession(gpa, io, repo, &remote, remote.urls[0], options);
    defer session.deinit(io);
    return session.negotiateOnly(gpa, io, repo.objectDatabase(), .{
        .wants = &.{},
        .tips = restrict orelse &.{},
        .include_haves = include orelse &.{},
        .negotiation = try negotiationAlgorithm(repo.configuration()),
    });
}

/// The shallow boundary across a fetch: the one before it, put back if
/// the fetch fails before `.git/shallow` is written, and the remote's roots
/// the fetch did not ask for.
const BoundaryChange = struct {
    old: Oid.Set,
    /// Whether `repo.objectDatabase().shallow` is a new set, `old` kept beside it.
    moved: bool = false,
    /// A shallow remote's boundary, on a fetch that did not ask for one:
    /// walked with for the connectivity check, and kept only as
    /// `update_shallow` says.
    remote_roots: []const Oid = &.{},

    /// Take the boundary the server drew. Walks from here on stop at it;
    /// it is written once everything below the refs is known to be here.
    fn take(
        b: *BoundaryChange,
        arena: Allocator,
        gpa: Allocator,
        repo: *Repository,
        info: *fetch_pack.ShallowInfo,
        advertised: []const Oid,
        deepened: bool,
    ) Error!void {
        assert.invariant(!b.moved, "a fetch takes the server's boundary once");
        if (!deepened) try info.shallow.appendSlice(gpa, advertised);
        if (info.shallow.items.len == 0 and info.unshallow.items.len == 0) return;
        if (!deepened) {
            var roots: std.ArrayList(Oid) = .empty;
            for (info.shallow.items) |oid| {
                if (!b.old.contains(oid)) try roots.append(arena, oid);
            }
            b.remote_roots = try roots.toOwnedSlice(arena);
        }
        repo.objectDatabase().shallow = try shallow_mod.apply(gpa, &b.old, info.shallow.items, info.unshallow.items);
        b.moved = true;
    }

    /// The new boundary is written: a later failure leaves it, as it leaves
    /// the file, which every walk and the next write go by.
    fn keep(b: *BoundaryChange, gpa: Allocator) void {
        assert.invariant(b.moved, "only a boundary that moved is written");
        b.old.deinit(gpa);
        b.old = .empty;
        b.moved = false;
    }

    /// Put the old boundary back, after a failure.
    fn restore(b: *BoundaryChange, gpa: Allocator, repo: *Repository) void {
        if (!b.moved) return;
        repo.objectDatabase().shallow.deinit(gpa);
        repo.objectDatabase().shallow = b.old;
        b.moved = false;
    }

    /// Release the old boundary, once a new one replaced it for good.
    fn release(b: *BoundaryChange, gpa: Allocator) void {
        if (b.moved) b.old.deinit(gpa);
    }
};

/// What `followTags` asks about.
const Following = struct {
    remote_refs: []const protocol.RemoteRef,
    local: *const LocalIndex,
    map: []const MapEntry,
    tips: Tips,
    here: Here,
    progress: ?progress_mod.Progress,
    receive: index_pack.Options,
    came: *Came,
    missing: ?*Oid,
};

/// git's automatic tag following: the remote tags that point at what the
/// fetch brought, with the objects of those not here whole fetched too.
/// What the fetch brought is known to be whole by now.
fn followTags(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, session: *transport.Session, pack_dir: Io.Dir, f: Following) Error![]MapEntry {
    var backfill: std.ArrayList(MapEntry) = .empty;
    try findNonLocalTags(arena, gpa, io, repo, f.remote_refs, f.local, &backfill, f.map);
    var known: std.ArrayList(Oid) = .empty;
    try known.appendSlice(arena, f.here.known.oids);
    for (f.map) |entry| try known.append(arena, entry.oid);
    const here: Here = .{ .known = try .of(arena, known.items), .partial = f.here.partial };
    const had = try objectsHad(arena, gpa, io, repo, backfill.items, here);
    const missing_tags = try wantsInOrder(arena, f.remote_refs, backfill.items, &had);
    if (missing_tags.oids.len == 0) return backfill.items;
    const fetched = try session.fetch(gpa, io, .{ .db = repo.objectDatabase(), .pack_dir = .of(pack_dir), .request = .{
        .wants = missing_tags.oids,
        .want_names = missing_tags.names,
        .tips = f.tips.ours,
        .common_tips = f.tips.common,
        .include_tag = false,
    } }, .{ .progress = f.progress, .receive = f.receive });
    f.came.* = .{ .name = fetched.pack, .objects = fetched.objects, .keep = fetched.keep };
    takeFetchedValues(session, backfill.items);
    var tags: std.ArrayList(Oid) = .empty;
    for (backfill.items) |entry| try tags.append(arena, entry.oid);
    try checkHere(arena, gpa, io, repo, tags.items, .{ .here = here, .had = &had, .missing = f.missing });
    return backfill.items;
}

/// Write the commit-graph `fetch.writeCommitGraph` asks for. A failure is
/// a warning, as git's is: the fetch itself is done. A cancel is returned.
fn writeCommitGraph(gpa: Allocator, io: Io, repo: *Repository, warnings: ?*warning.Warnings) Error!void {
    _ = accelerators.writeConfiguredCommitGraph(gpa, io, repo, .fetch) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        try warning.note(warnings, .{ .commit_graph_write_failed = @errorName(err) });
    };
}

/// The refspecs a fetch follows.
const Asked = struct {
    /// The command line's.
    cli: []const Refspec,
    /// The remote's, with `refs/tags/*:refs/tags/*` for `pruneTags`.
    configured: []const Refspec,
    /// The current branch's `merge` settings, when it follows this remote.
    branch_merge: []const []const u8,
    /// `cli` when it names any, else `configured`: what negative refspecs
    /// and pruning go by.
    specs: []const Refspec,
    /// The remote's own, which refs the command line fetched also go to.
    remote_fetch: []const Refspec,
    /// `--prefetch`: no `HEAD` when nothing is asked.
    prefetch: bool = false,

    /// `filter_prefetch_refspec` over every list.
    fn prefetched(asked: Asked, arena: Allocator) Allocator.Error!Asked {
        var out = asked;
        out.cli = try filterPrefetch(arena, asked.cli);
        out.configured = try filterPrefetch(arena, asked.configured);
        out.remote_fetch = try filterPrefetch(arena, asked.remote_fetch);
        out.specs = if (out.cli.len != 0) out.cli else out.configured;
        out.prefetch = true;
        return out;
    }
};

/// git's `filter_prefetch_refspec`: a negative refspec kept; one with no
/// destination, or a source under `refs/tags/`, left out; each other's
/// destination under `refs/prefetch/` (in place of `refs/`), forced.
fn filterPrefetch(arena: Allocator, specs: []const Refspec) Allocator.Error![]const Refspec {
    var out: std.ArrayList(Refspec) = .empty;
    for (specs) |spec| {
        if (spec.negative) {
            try out.append(arena, spec);
            continue;
        }
        const dst = spec.dst orelse continue;
        if (std.mem.startsWith(u8, spec.src, "refs/tags/")) continue;
        var moved = spec;
        moved.dst = try arena.print("refs/prefetch/{s}", .{if (std.mem.startsWith(u8, dst, "refs/")) dst["refs/".len..] else dst});
        moved.force = true;
        try out.append(arena, moved);
    }
    return out.items;
}

/// The refspecs `refspecs` and `remote` ask for, `tags_refspec` adding
/// the tags `pruneTags` prunes by. The current branch's settings are kept
/// in `branch_config`, which the merge names point into.
fn askedRefspecs(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    refspecs: []const []const u8,
    tags_refspec: bool,
    branch_config: *?remote_mod.Branch,
) Error!Asked {
    var cli: std.ArrayList(Refspec) = .empty;
    for (refspecs) |text| {
        try cli.append(arena, Refspec.parse(try arena.dupe(u8, text), .fetch, repo.objectFormat()) catch return error.InvalidRefspec);
    }

    // `pruneTags` is a refspec: fetching every tag is how it knows which
    // are gone. A configured remote's joins its own, a URL's too where
    // settings are kept for it; any other URL's is all that is asked for,
    // unless the caller names refspecs, which prune no tags.
    var configured: std.ArrayList(Refspec) = .empty;
    try configured.appendSlice(arena, remote.fetch);
    if (tags_refspec) {
        const every_tag = try Refspec.parse("refs/tags/*:refs/tags/*", .fetch, repo.objectFormat());
        if (remote.configured) {
            try configured.append(arena, every_tag);
        } else if (cli.items.len == 0) try cli.append(arena, every_tag);
    }

    var branch_merge: []const []const u8 = &.{};
    const current = try repo.refStore().currentBranch(gpa, io);
    defer if (current) |c| gpa.free(c);
    if (current) |name| {
        branch_config.* = try remote_mod.Branch.get(gpa, repo.configuration(), name);
        const b = &branch_config.*.?;
        if (b.merge.len != 0 and b.remote != null and remote.name != null and std.mem.eql(u8, b.remote.?, remote.name.?)) {
            branch_merge = b.merge;
        }
    }
    return .{
        .cli = cli.items,
        .configured = configured.items,
        .branch_merge = branch_merge,
        .specs = if (cli.items.len != 0) cli.items else configured.items,
        .remote_fetch = remote.fetch,
    };
}

/// The session a fetch from `remote` at `url` talks over.
fn openSession(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, url: []const u8, options: Options) Error!transport.Session {
    const session = try transport.Session.open(gpa, io, url, .{ .service = .upload_pack, .kind = repo.objectFormat() }, .{
        .means = options.means,
        .config = repo.configuration(),
        .remote_name = remote.name,
        .service_program = remote.upload_pack,
        .proxy = options.proxy,
        .progress = options.progress,
        .prompt = options.prompt,
        .auth_failure = options.auth_failure,
        .message = options.message,
        .max_message_bytes = options.max_message_bytes,
        .warnings = options.warnings,
        // A credential's expiry is checked against the caller's time.
        .now = gitdate.timestamp(options.who.when_secs),
        .repository = repo,
        .who = options.who,
        .hooks = options.hooks,
        .from_user = options.from_user,
        .server_options = options.server_options,
    });
    return session;
}

/// The ref prefixes to ask the server for: those the refspecs can name,
/// as git asks.
fn refPrefixes(arena: Allocator, asked: Asked, tags: bool, follow_head: bool) Error![]const []const u8 {
    var prefixes: std.ArrayList([]const u8) = .empty;
    for (asked.specs) |spec| try addPrefixes(arena, &prefixes, spec);
    if (asked.cli.len == 0) {
        for (asked.branch_merge) |merge| try expandPrefix(arena, &prefixes, merge);
        if (asked.specs.len == 0) try prefixes.append(arena, "HEAD");
    }
    if (prefixes.items.len != 0 and tags) try prefixes.append(arena, "refs/tags/");
    if (prefixes.items.len != 0 and follow_head) try prefixes.append(arena, "HEAD");
    return prefixes.items;
}

/// The ref map, and whether a refspec that keeps refs asked for tags to
/// follow.
const RefMap = struct { map: std.ArrayList(MapEntry), autotags: bool };

/// git's `get_ref_map`: what the command line names, else the configured
/// refspecs and the branch's merge settings, else the remote's `HEAD`,
/// with the tags `tags` asks for, negative refspecs applied and duplicates
/// dropped.
fn refMap(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    remote_refs: *const protocol.RefList,
    asked: Asked,
    tags: remote_mod.TagMode,
    local: *const LocalIndex,
) Error!RefMap {
    var map: std.ArrayList(MapEntry) = .empty;
    var autotags = false;
    if (asked.cli.len != 0) {
        for (asked.cli) |spec| {
            try fetchMap(arena, &map, remote_refs.refs, spec, false, .merge);
            if (spec.dst) |dst| {
                if (dst.len != 0) autotags = true;
            }
        }
    } else if (asked.configured.len != 0 or asked.branch_merge.len != 0) {
        for (asked.configured, 0..) |spec, i| {
            const before = map.items.len;
            try fetchMap(arena, &map, remote_refs.refs, spec, false, .not_for_merge);
            if (spec.dst) |dst| {
                if (dst.len != 0) autotags = true;
            }
            if (i == 0 and asked.branch_merge.len == 0 and map.items.len > before and !spec.pattern) {
                map.items[before].status = .merge;
            }
        }
        for (asked.branch_merge) |merge| {
            var found = false;
            for (map.items) |*entry| {
                if (ref_names.refnameMatch(merge, entry.name) != 0) {
                    entry.status = .merge;
                    found = true;
                    break;
                }
            }
            if (found) continue;
            const spec: Refspec = .{ .src = merge, .dst = null };
            try fetchMap(arena, &map, remote_refs.refs, spec, true, .merge);
        }
    } else if (!asked.prefetch) {
        const head = remote_refs.find("HEAD") orelse return error.RemoteRefNotFound;
        if (head.unborn) return error.RemoteRefNotFound;
        try map.append(arena, .{ .name = "HEAD", .oid = head.oid, .dst = null, .force = false, .status = .merge });
    }

    if (tags == .all) {
        try fetchMap(arena, &map, remote_refs.refs, try Refspec.parse("refs/tags/*:refs/tags/*", .fetch, repo.objectFormat()), false, .not_for_merge);
    } else if (tags == .auto and autotags) {
        try findNonLocalTags(arena, gpa, io, repo, remote_refs.refs, local, &map, null);
    }

    // Refs the command line fetched are also kept where the configured
    // refspecs would keep them, without a line in `FETCH_HEAD`.
    if (asked.cli.len != 0 and remote.name != null) {
        const named = map.items.len;
        for (asked.remote_fetch) |spec| {
            if (spec.negative) continue;
            for (0..named) |i| {
                // The map grows as it is walked; each entry is taken by
                // value before anything is appended.
                const entry = map.items[i];
                const dst = (try spec.mapSource(arena, entry.name)) orelse continue;
                if (!validLocal(dst)) continue;
                try map.append(arena, .{ .name = entry.name, .oid = entry.oid, .dst = dst, .force = spec.force, .status = .ignore });
            }
        }
    }

    try applyNegative(arena, &map, asked.specs);
    _ = try removeDuplicates(gpa, &map);
    return .{ .map = map, .autotags = autotags };
}

/// `error.WouldUpdateCheckedOutBranch` when the map would write a branch a
/// working tree holds, one with no commit yet included, and one a rebase or
/// a bisection there comes back to: git's `check_not_current_branch`.
fn refuseCheckedOut(arena: Allocator, io: Io, repo: *Repository, map: []const MapEntry) Error!void {
    const held = try head_mod.checkedOutBranches(arena, io, repo);
    for (map) |entry| {
        if (held.contains(entry.dst orelse continue)) return error.WouldUpdateCheckedOutBranch;
    }
}

/// A local ref whose remote ref is gone, and the object it named when the
/// refs were listed.
const Stale = struct { name: []const u8, oid: Oid };

/// The local refs `specs` keep whose remote ref the map no longer fetches:
/// git's `get_stale_heads`. One whose remote ref a negative refspec leaves
/// out is not this fetch's to judge, and stays. In `arena`.
fn staleRefs(
    arena: Allocator,
    gpa: Allocator,
    local_refs: []const refs_mod.Named,
    map: []const MapEntry,
    specs: []const Refspec,
) Error![]const Stale {
    var stale: std.ArrayList(Stale) = .empty;
    var fetched_names: std.StringHashMapUnmanaged(void) = .empty;
    defer fetched_names.deinit(gpa);
    for (map) |m| try fetched_names.put(gpa, m.name, {});
    for (local_refs) |entry| {
        const oid = switch (entry.target) {
            .direct => |oid| oid,
            .symbolic => continue,
        };
        var matched = false;
        var gone = true;
        for (specs) |spec| {
            if (spec.negative) continue;
            const source = (try spec.mapDestination(arena, entry.name)) orelse continue;
            if (refspec_mod.excluded(specs, source)) gone = false;
            matched = true;
            if (fetched_names.contains(source)) gone = false;
        }
        if (matched and gone) try stale.append(arena, .{ .name = try arena.dupe(u8, entry.name), .oid = oid });
    }
    return stale.items;
}

/// How many refs one transaction prunes. Each transaction reads and writes
/// `packed-refs` once, however many it deletes, and holds a lock file open
/// for each ref until it ends.
const prune_batch = 100;

/// Delete the stale refs, with their logs: git's `prune_refs`. A ref that
/// has moved since it was listed is kept, and the prune refused. git prunes
/// in one transaction, and so does this when a hook is told of it, short of
/// refs that cannot share one.
fn pruneStale(io: Io, repo: *Repository, stale: []const Stale, runner: ?*hooks_mod.Runner) Error!void {
    const batch = if (runner == null) prune_batch else stale.len;
    var next: usize = 0;
    while (next < stale.len) {
        var end = next + 1;
        while (end < stale.len and end - next < batch and !sharesLock(stale[next..end], stale[end].name)) end += 1;
        var tx = repo.beginRefs(runner);
        defer tx.deinit(io);
        try deleteStale(&tx, stale[next..end]);
        // Deleting the ref deletes its log, in either format.
        try tx.commit(io, null);
        next = end;
    }
}

/// Whether `name` differs from a ref of `batch` by case alone. A file
/// system that folds case has one lock file for the two, so one transaction
/// cannot hold both.
fn sharesLock(batch: []const Stale, name: []const u8) bool {
    for (batch) |ref| {
        if (std.ascii.eqlIgnoreCase(ref.name, name)) return true;
    }
    return false;
}

fn deleteStale(tx: *refs_mod.Transaction, stale: []const Stale) Error!void {
    // git expects no value.
    for (stale) |ref| try tx.change(ref.name, null, .{ .matches = ref.oid }, .{ .untold_old = true });
}

fn staleNames(arena: Allocator, stale: []const Stale) Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, stale.len);
    for (names, stale) |*name, ref| name.* = ref.name;
    return names;
}

/// What negotiation starts from: every local ref's object and `HEAD`'s,
/// what the alternates' refs name (git's `insert_one_alternate_object`),
/// and those of them the server also advertised. `known` is the first of
/// these whatever the negotiation is restricted to.
const Tips = struct { ours: []const Oid, common: []const Oid, known: []const Oid };

/// git's `fetch.negotiationAlgorithm`, `feature.experimental` making
/// `skipping` the default, as `prepare_repo_settings` reads them.
fn negotiationAlgorithm(config: *const config_mod.Config) Error!fetch_pack.Negotiation {
    const experimental = try config.getBool("feature.experimental", false);
    const default: fetch_pack.Negotiation = if (experimental) .skipping else .consecutive;
    const text = config.get("fetch.negotiationalgorithm") orelse return default;
    for ([_]fetch_pack.Negotiation{ .skipping, .noop, .consecutive }) |algorithm| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(algorithm))) return algorithm;
    }
    if (std.ascii.eqlIgnoreCase(text, "default")) return default;
    return error.UnknownNegotiationAlgorithm;
}

/// git's `add_negotiation_tips`: each name's object (a name that names
/// nothing passed over), or every ref a pattern matches -- under `refs/`
/// unless it starts there, `*` crossing `/` -- with git's warning for a
/// pattern that matches none. `null` for no names.
fn resolveTips(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, names: []const []const u8, from: []const u8, options: Options) Error!?[]const Oid {
    if (names.len == 0) return null;
    var oids: std.ArrayList(Oid) = .empty;
    var listing: ?refs_mod.Store.Listing = null;
    defer if (listing) |*l| l.deinit();
    for (names) |name| {
        const glob_like = for (name) |c| {
            if (glob.isSpecial(c)) break true;
        } else false;
        if (!glob_like) {
            const oid = rev_parse.resolve(gpa, io, repo.revisionSource(), name, .{ .clock = .{ .now = gitdate.timestamp(options.who.when_secs), .local_offset_minutes = options.who.offset_minutes } }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            };
            if (!try repo.objectDatabase().exists(io, oid)) return error.NegotiationTipMissing;
            try oids.append(arena, oid);
            continue;
        }
        if (listing == null) listing = try repo.refStore().list(gpa, io, "refs/");
        const pattern = if (std.mem.startsWith(u8, name, "refs/")) name else try arena.print("refs/{s}", .{name});
        const before = oids.items.len;
        for (listing.?.entries) |entry| {
            if (!try glob.matches(gpa, pattern, entry.name, .{ .pathname = false })) continue;
            const oid = switch (entry.target) {
                .direct => |oid| oid,
                .symbolic => (try repo.refStore().readOid(arena, io, entry.name)) orelse continue,
            };
            try oids.append(arena, oid);
        }
        if (oids.items.len == before) try warning.note(options.warnings, .{ .negotiation_tip_unmatched = .{ .from = from, .pattern = name } });
    }
    return oids.items;
}

/// Where the haves start: every ref's tip and `HEAD`, or the
/// `restrict`ed tips alone, and the alternates' refs either way; and the
/// remote's refs this repository has, offered first.
fn negotiationTips(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, local_refs: []const refs_mod.Named, remote_refs: []const protocol.RemoteRef, options: Options, how: struct { restrict: ?[]const Oid, deepen: bool }) Error!Tips {
    var tips: std.ArrayList(Oid) = .empty;
    for (local_refs) |entry| switch (entry.target) {
        .direct => |oid| try tips.append(arena, oid),
        .symbolic => {},
    };
    const refs_end = tips.items.len;
    if (try repo.refStore().read(gpa, io, "HEAD")) |head| switch (head) {
        .direct => |oid| try tips.append(arena, oid),
        .symbolic => |target| gpa.free(target),
    };
    const borrowed = try alternate_refs.read(gpa, io, repo, options.means.programs, options.warnings);
    defer gpa.free(borrowed);
    var alternates: usize = 0;
    for (borrowed) |oid| {
        // Only what is here to be had: an object an alternate's ref names
        // and no longer has is passed over, as git parses it first.
        if (!try repo.objectDatabase().exists(io, oid)) continue;
        try tips.append(arena, oid);
        alternates += 1;
    }
    // What is complete here: the refs' history, and the alternates'.
    var complete_from: std.ArrayList(Oid) = .empty;
    try complete_from.appendSlice(arena, tips.items[0..refs_end]);
    try complete_from.appendSlice(arena, tips.items[tips.items.len - alternates ..]);
    const common = if (how.deepen) &.{} else try knownCommon(arena, gpa, io, repo, complete_from.items, remote_refs);
    // git's `mark_tips`: the restricted tips in place of the refs, the
    // alternates' as before.
    if (how.restrict) |only| {
        var ours: std.ArrayList(Oid) = .empty;
        try ours.appendSlice(arena, only);
        try ours.appendSlice(arena, tips.items[tips.items.len - alternates ..]);
        return .{ .ours = ours.items, .common = common, .known = tips.items };
    }
    return .{ .ours = tips.items, .common = common, .known = tips.items };
}

/// git's `mark_complete_and_common_ref`: the commits complete here -- the
/// refs' and the alternates' tips, and their history back to the newest
/// date among the remote's refs this repository has -- and of the remote's
/// refs, in its order, those whose commit is one of them: what the
/// negotiation takes the server to have.
fn knownCommon(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, from: []const Oid, remote_refs: []const protocol.RemoteRef) Error![]const Oid {
    const db = repo.objectDatabase();
    var cutoff: ?i64 = null;
    for (remote_refs) |ref| {
        if (!try db.exists(io, ref.oid)) continue;
        if ((try db.readHeader(io, ref.oid)).type != .commit) continue;
        const when = (try readCommit(arena, gpa, io, db, ref.oid)).time;
        if (cutoff == null or cutoff.? < when) cutoff = when;
    }
    const Item = struct {
        time: i64,
        order: u64,
        oid: Oid,
        fn newerFirst(_: void, a: @This(), b: @This()) std.math.Order {
            if (a.time != b.time) return std.math.order(b.time, a.time);
            return std.math.order(a.order, b.order);
        }
    };
    var queue: std.PriorityQueue(Item, void, Item.newerFirst) = .empty;
    defer queue.deinit(gpa);
    var complete: Oid.Map([]const Oid) = .empty;
    defer complete.deinit(gpa);
    var order: u64 = 0;
    for (from) |tip| {
        const oid = (try commitOf(io, repo, tip)) orelse continue;
        if (complete.contains(oid)) continue;
        const c = try readCommit(arena, gpa, io, db, oid);
        try complete.put(gpa, oid, c.parents);
        try queue.push(gpa, .{ .time = c.time, .order = order, .oid = oid });
        order += 1;
    }
    // `mark_recent_complete_commits`: the most recent first, to the cutoff.
    if (cutoff) |cut| if (cut != 0) while (queue.peek()) |item| {
        if (item.time < cut) break;
        _ = queue.pop();
        for (complete.get(item.oid).?) |parent| {
            if (complete.contains(parent) or !try db.exists(io, parent)) continue;
            const c = try readCommit(arena, gpa, io, db, parent);
            try complete.put(gpa, parent, c.parents);
            try queue.push(gpa, .{ .time = c.time, .order = order, .oid = parent });
            order += 1;
        }
    };
    var common: std.ArrayList(Oid) = .empty;
    for (remote_refs) |ref| {
        const oid = (try commitOf(io, repo, ref.oid)) orelse continue;
        if (complete.contains(oid)) try common.append(arena, oid);
    }
    return common.items;
}

/// A commit's date and parents (as the shallow boundary and grafts give
/// them), the parents `arena`'s.
fn readCommit(arena: Allocator, gpa: Allocator, io: Io, db: *odb_mod.Odb, oid: Oid) Error!struct { time: i64, parents: []const Oid } {
    const found = try db.read(io, oid);
    defer db.allocator().free(found.bytes);
    var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
    defer commit.deinit();
    return .{ .time = commit.committer.when_secs, .parents = try arena.dupe(Oid, rev_walk.parentsOf(db, oid, commit.parents)) };
}

/// How a fetched pack is received: checked by `checks`, its missing
/// objects promised when `promisor`, its links kept in `links` when set.
fn receiveOptions(repo: *Repository, checks: ?*const fsck.Rules, promisor: bool, warnings: ?*warning.Warnings, links: ?*index_pack.Links) config_mod.ValueError!index_pack.Options {
    return .{
        .keep = true,
        .fsck = checks,
        .promised = promisor,
        .warnings = warnings,
        .reverse_index = try rev_index.wanted(repo.configuration()),
        .links = links,
        .threads = index_pack.configuredThreads(repo.configuration()),
    };
}

/// Take the values a remote helper's import learned for `entries`.
fn takeFetchedValues(session: *const transport.Session, entries: []MapEntry) void {
    for (entries) |*entry| if (session.fetchedValue(entry.name)) |oid| {
        entry.oid = oid;
    };
}

/// What a fetch takes to be here with everything below it.
const Here = struct {
    known: Known,
    /// Objects may be left out of this repository on purpose, promised by
    /// a remote: what is not here says nothing, and an object that is here
    /// is taken to be whole.
    partial: bool,

    /// What the refs, `HEAD` and the alternates' refs name.
    const Known = struct {
        oids: []const Oid,
        set: Oid.Set,

        fn of(arena: Allocator, oids: []const Oid) Allocator.Error!Known {
            var set: Oid.Set = .empty;
            try set.ensureTotalCapacity(arena, @intCast(oids.len));
            for (oids) |oid| set.putAssumeCapacity(oid, {});
            return .{ .oids = oids, .set = set };
        }
    };
};

/// git's `check_exist_and_connected`: the objects of `entries` that need
/// not be asked for. One a ref names is had where it exists; the others that
/// exist are had when everything they reach past the refs is here, and
/// otherwise none of them is. In `arena`.
fn objectsHad(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, entries: []const MapEntry, here: Here) Error!Oid.Set {
    const db = repo.objectDatabase();
    var had: Oid.Set = .empty;
    var unnamed: std.ArrayList(Oid) = .empty;
    for (entries) |entry| {
        if (had.contains(entry.oid) or !try db.exists(io, entry.oid)) continue;
        if (here.partial or here.known.set.contains(entry.oid)) {
            try had.put(arena, entry.oid, {});
        } else try unnamed.append(arena, entry.oid);
    }
    if (unnamed.items.len == 0) return had;
    const whole = connected.whole(gpa, io, db, unnamed.items, here.known.oids) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // What cannot be read is asked for again.
        else => false,
    };
    if (whole) for (unnamed.items) |oid| try had.put(arena, oid, {});
    return had;
}

/// The index of the pack that came, `null` when none did.
fn receivedIndex(gpa: Allocator, io: Io, repo: *Repository, pack_dir: Io.Dir, name: ?Oid) Error!?pack.Index {
    const oid = name orelse return null;
    var hex: [hash.max_hex_len]u8 = undefined;
    var idx_buf: [96]u8 = undefined;
    const idx_name = std.mem.print(&idx_buf, "pack-{s}.idx", .{oid.hex(&hex)}) catch assert.never("the longest hex name is 64 digits, 73 bytes with the words around it");
    return try pack.Index.open(gpa, io, pack_dir, idx_name, .{ .kind = repo.objectFormat() });
}

/// What `checkConnected` checks.
const Received = struct {
    /// The index of the pack that came, if one did.
    fresh: ?*const pack.Index,
    links: *const index_pack.Links,
    map: []const MapEntry,
    here: Here,
    /// What was here whole before.
    had: *const Oid.Set,
    promisor: bool,
    missing: ?*Oid,
};

/// Everything below the map's refs is here: every name the pack holds is
/// looked up, and where the history leaves the pack -- a commit's parent, or
/// a ref whose object did not come in it -- `checkHere` takes it on.
fn checkConnected(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, r: Received) Error!void {
    const db = repo.objectDatabase();
    var tips: std.ArrayList(Oid) = .empty;
    for (r.map) |entry| try tips.append(arena, entry.oid);
    var outside: std.ArrayList(Oid) = .empty;
    if (r.fresh) |index| {
        try object_walk.checkReceived(gpa, io, db, tips.items, .{ .fresh = index, .links = r.links, .missing_out = r.missing, .promisor = r.promisor });
        for (tips.items) |tip| if ((try index.find(tip)) == null) try outside.append(arena, tip);
        if (!r.here.partial) for (r.links.parents.items) |pair| {
            const child, const parent = pair;
            if (db.isShallow(child) or r.here.known.set.contains(parent) or (try index.find(parent)) != null) continue;
            try outside.append(arena, parent);
        };
    } else outside = tips;
    try checkHere(arena, gpa, io, repo, outside.items, .{ .here = r.here, .had = r.had, .missing = r.missing });
}

/// How `checkHere` checks.
const HereOptions = struct {
    here: Here,
    /// What was checked before.
    had: *const Oid.Set,
    missing: ?*Oid,
};

/// `error.MissingObject` unless each of `oids` is here, and everything it
/// reaches that the refs do not.
fn checkHere(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, oids: []const Oid, o: HereOptions) Error!void {
    const db = repo.objectDatabase();
    var seen: Oid.Set = .empty;
    var unnamed: std.ArrayList(Oid) = .empty;
    for (oids) |oid| {
        if (o.had.contains(oid) or (try seen.getOrPut(arena, oid)).found_existing) continue;
        if (!try db.exists(io, oid)) {
            if (o.missing) |out| out.* = oid;
            return error.MissingObject;
        }
        if (o.here.partial or o.here.known.set.contains(oid)) continue;
        try unnamed.append(arena, oid);
    }
    if (unnamed.items.len == 0) return;
    if (try connected.whole(gpa, io, db, unnamed.items, o.here.known.oids)) return;
    // Which object it is, for `Options.missing`.
    if (o.missing) |out| try object_walk.checkConnected(gpa, io, db, unnamed.items, .{ .missing_out = out });
    return error.MissingObject;
}

/// What `settleRemoteRoots` settles.
const RemoteRoots = struct {
    fresh: ?*const pack.Index,
    /// The map, then the tags fetched after it.
    passes: [2][]MapEntry,
    /// A shallow remote's roots this fetch did not ask for.
    remote_roots: []const Oid,
    /// The boundary before the fetch.
    old_boundary: *const Oid.Set,
    update_shallow: bool,
};

/// A shallow remote's roots are taken, as `update_shallow` says, only where
/// a ref needs them; a ref that needs one not taken is marked rejected.
fn settleRemoteRoots(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, r: RemoteRoots) Error!void {
    if (r.remote_roots.len == 0) return;
    // Which refs need which of the remote's roots: git's
    // `assign_shallow_commits_to_refs`, walking what came in the
    // pack — what was here before is whole below it.
    var needed: Oid.Set = .empty;
    var roots: Oid.Set = .empty;
    for (r.remote_roots) |oid| {
        const arrived = if (r.fresh) |index| (try index.find(oid)) != null else false;
        if (arrived) try roots.put(arena, oid, {});
    }
    for (r.passes) |entries| for (entries) |*entry| {
        const reached = try rootsReached(arena, io, repo, entry.oid, &roots, r.fresh, r.old_boundary);
        if (reached.len == 0) continue;
        if (r.update_shallow) {
            for (reached) |root| try needed.put(arena, root, {});
        } else entry.rejected_shallow = true;
    };
    // Whole before it takes the place of the one there.
    var boundary = try r.old_boundary.clone(gpa);
    errdefer boundary.deinit(gpa);
    var it = needed.keyIterator();
    while (it.next()) |root| try boundary.put(gpa, root.*, {});
    repo.objectDatabase().shallow.deinit(gpa);
    repo.objectDatabase().shallow = boundary;
}

/// The lines of `FETCH_HEAD`, the updates reported, and the ref writes,
/// all in `arena`.
const Plan = struct {
    fetch_head: []const HeadEntry,
    /// `writeRefs` marks the ones it could not write.
    updates: []Update,
    pending: []const Pending,
};

/// git's `store_updated_refs`: each pass's refs, those for merging first,
/// into `FETCH_HEAD` and the refs they are kept in, each decided by
/// `update_local_ref`'s rules.
fn planUpdates(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    passes: [2][]MapEntry,
    display_url: []const u8,
    rla: []const u8,
    options: Options,
    local: *const LocalIndex,
) Error!Plan {
    var fetch_head: std.ArrayList(HeadEntry) = .empty;
    var updates: std.ArrayList(Update) = .empty;
    var pending: std.ArrayList(Pending) = .empty;
    for (passes) |entries| {
        for ([_]HeadStatus{ .merge, .not_for_merge, .ignore }) |want_status| {
            for (entries) |*entry| {
                // Only a commit can be merged.
                if (entry.status == .merge and !try isCommitish(io, repo, entry.oid)) entry.status = .not_for_merge;
                if (entry.status != want_status) continue;
                if (entry.rejected_shallow) {
                    // Left out of FETCH_HEAD and not written, as git leaves
                    // it.
                    const name = entry.dst orelse entry.name;
                    try warning.note(options.warnings, .{ .shallow_update_rejected = name });
                    if (entry.dst) |dst| try updates.append(arena, .{
                        .remote_ref = entry.name,
                        .local_ref = dst,
                        .old = if (local.names.get(dst)) |v| v else null,
                        .new = entry.oid,
                        .result = .rejected_shallow,
                    });
                    continue;
                }
                if (entry.status != .ignore) {
                    try fetch_head.append(arena, .{
                        .oid = entry.oid,
                        .for_merge = entry.status == .merge,
                        .description = try describe(arena, entry.name, display_url),
                    });
                }
                const dst = entry.dst orelse continue;
                // `refMap` and `findNonLocalTags` keep only destinations
                // under `refs/` with a well-formed name.
                assert.invariant(validLocal(dst), "the map keeps only well-formed destinations under refs/");
                const decision = try decide(gpa, io, repo, entry.*, dst, options.force, local);
                try updates.append(arena, .{
                    .remote_ref = entry.name,
                    .local_ref = dst,
                    .old = decision.old,
                    .new = entry.oid,
                    .result = decision.result,
                });
                const message = decision.message orelse continue;
                try pending.append(arena, .{
                    .update = updates.items.len - 1,
                    .name = dst,
                    .old = decision.old,
                    .new = entry.oid,
                    // `s_update_ref`'s `check_old`.
                    .expects_old = decision.result == .fast_forward or decision.result == .forced,
                    .message = try arena.print("{s}: {s}", .{ rla, message }),
                });
            }
        }
    }
    return .{ .fetch_head = fetch_head.items, .updates = updates.items, .pending = pending.items };
}

/// A ref to be written, and the reflog line it gets.
const Pending = struct {
    /// Its place in `Plan.updates`.
    update: usize,
    name: []const u8,
    old: ?Oid,
    new: Oid,
    /// Whether git expects `old` of the ref, and its hook reads it.
    expects_old: bool,
    message: []const u8,
};

/// Write the updates. With `atomic` they are one transaction, the stale refs
/// deleted in it, and a refused update anywhere leaves every ref as it was,
/// as git's `--atomic` does. Without it a ref that cannot be written for its
/// own sake -- its name, its lock, its value moved -- is marked
/// `not_written` in `updates` and the others are written, as git writes
/// them: one transaction when a hook is told of them, as git makes one, and
/// otherwise one each, so a fetch of many refs holds one lock at a time.
/// Whether the refs were written.
fn writeRefs(io: Io, repo: *Repository, pending: []const Pending, options: Options, updates: []Update, stale: []const Stale) Error!bool {
    if (!options.atomic and options.hooks == null) {
        for (pending) |p| {
            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            tx.allow_failure = true;
            try tx.update(p.name, .{ .direct = p.new }, expectation(p.old));
            try tx.commit(io, .{ .who = options.who, .message = p.message, .policy = repo.reflogPolicy() });
            if (tx.rejected.items.len != 0) updates[p.update].result = .not_written;
        }
        return true;
    }
    const refused = options.atomic and for (updates) |u| {
        if (u.rejected()) break true;
    } else false;
    if (options.hooks == null) {
        if (refused) return false;
        if (pending.len == 0 and stale.len == 0) return true;
    }
    var tx = repo.beginRefs(options.hooks);
    defer tx.deinit(io);
    tx.allow_failure = !options.atomic;
    if (options.atomic) try deleteStale(&tx, stale);
    // One transaction, each ref's log line in its own words.
    for (pending) |p| try tx.change(p.name, .{ .direct = p.new }, expectation(p.old), .{ .message = p.message, .untold_old = !p.expects_old });
    if (refused) {
        // git has the others queued by then and gives them up, which its
        // hook is told.
        tx.abort(io);
        return false;
    }
    // git commits it with nothing in it too, and its hook is told.
    try tx.commit(io, .{ .who = options.who, .policy = repo.reflogPolicy() });
    if (tx.rejected.items.len != 0) for (pending) |p| {
        for (tx.rejected.items) |refused_edit| {
            if (std.mem.eql(u8, refused_edit.name, p.name)) updates[p.update].result = .not_written;
        }
    };
    return true;
}

fn expectation(old: ?Oid) refs_mod.Expected {
    return if (old) |oid| .{ .matches = oid } else .must_not_exist;
}

/// What a fetch does with `refs/remotes/<name>/HEAD`: git's
/// `follow_remote_head_settings`.
const Follow = union(enum) {
    never,
    /// Make it where it is missing, git's default.
    create,
    /// Make it where it is missing, and say so where it names another
    /// branch than the remote's `HEAD`, unless that is the branch named
    /// (`warn-if-not-<branch>`).
    warn: ?[]const u8,
    /// Point it where the remote's `HEAD` points.
    always,
};

/// `remote.<name>.followRemoteHEAD`, else `fetch.followRemoteHEAD` (git
/// 2.56), else `create`; each the last value git knows, a word it does
/// not know passed over with its warning.
fn followRemoteHead(config: *const config_mod.Config, name: []const u8, warnings: ?*warning.Warnings) Error!Follow {
    var for_remote: ?Follow = null;
    var for_fetch: ?Follow = null;
    for (config.entries.items) |e| {
        if (!std.mem.eql(u8, e.name, "followremotehead")) continue;
        if (std.mem.eql(u8, e.section, "remote") and e.has_subsection and std.mem.eql(u8, e.subsection, name)) {
            // git reads a missing value as a NULL string, and crashes.
            const value = e.value orelse continue;
            if (std.mem.startsWith(u8, value, "warn-if-not-")) {
                for_remote = .{ .warn = value["warn-if-not-".len..] };
            } else for_remote = followWord(value) orelse {
                try warning.note(warnings, .{ .follow_remote_head_unknown = value });
                continue;
            };
        } else if (std.mem.eql(u8, e.section, "fetch") and !e.has_subsection) {
            const value = e.value orelse return error.FollowRemoteHeadWithoutValue;
            for_fetch = followWord(value) orelse {
                try warning.note(warnings, .{ .fetch_follow_remote_head_unknown = value });
                continue;
            };
        }
    }
    return for_remote orelse for_fetch orelse .create;
}

fn followWord(value: []const u8) ?Follow {
    if (std.mem.eql(u8, value, "never")) return .never;
    if (std.mem.eql(u8, value, "create")) return .create;
    if (std.mem.eql(u8, value, "warn")) return .{ .warn = null };
    if (std.mem.eql(u8, value, "always")) return .always;
    return null;
}

fn expandPrefix(arena: Allocator, prefixes: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
    for (ref_names.rev_parse_rules) |rule| {
        const star = std.mem.find(u8, rule, "{s}").?;
        try prefixes.append(arena, try std.mem.concat(arena, u8, &.{ rule[0..star], name, rule[star + 3 ..] }));
    }
}

/// git's `refspec_ref_prefixes` for one refspec.
fn addPrefixes(arena: Allocator, prefixes: *std.ArrayList([]const u8), spec: Refspec) Allocator.Error!void {
    if (spec.exact_oid or spec.negative) return;
    const src = if (spec.src.len == 0) "HEAD" else spec.src;
    if (spec.pattern) {
        const star = std.mem.findScalar(u8, src, '*').?;
        try prefixes.append(arena, src[0..star]);
    } else try expandPrefix(arena, prefixes, src);
}

/// git's `get_fetch_map`: the remote refs one refspec takes.
fn fetchMap(
    arena: Allocator,
    map: *std.ArrayList(MapEntry),
    remote_refs: []const protocol.RemoteRef,
    spec: Refspec,
    missing_ok: bool,
    status: HeadStatus,
) Error!void {
    if (spec.negative) return;
    if (spec.pattern) {
        for (remote_refs) |ref| {
            if (ref.unborn) continue;
            if (std.mem.findScalar(u8, ref.name, '^') != null) continue;
            const dst = (try spec.mapSource(arena, ref.name)) orelse continue;
            if (!validLocal(dst)) continue;
            try map.append(arena, .{ .name = try arena.dupe(u8, ref.name), .oid = ref.oid, .dst = dst, .force = spec.force, .status = status });
        }
        return;
    }
    const name = if (spec.src.len == 0) "HEAD" else spec.src;
    var entry: MapEntry = undefined;
    if (spec.exact_oid) {
        entry = .{ .name = try arena.dupe(u8, name), .oid = Oid.parse(if (name.len == 64) .sha256 else .sha1, name) catch return error.InvalidRefspec, .dst = null, .force = spec.force, .status = status };
    } else {
        var best: ?protocol.RemoteRef = null;
        var best_score: usize = 0;
        for (remote_refs) |ref| {
            if (ref.unborn) continue;
            const score = ref_names.refnameMatch(name, ref.name);
            if (score > best_score) {
                best = ref;
                best_score = score;
            }
        }
        const found = best orelse {
            if (missing_ok) return;
            return error.RemoteRefNotFound;
        };
        entry = .{ .name = try arena.dupe(u8, found.name), .oid = found.oid, .dst = null, .force = spec.force, .status = status };
    }
    if (spec.dst) |dst| {
        if (dst.len != 0) {
            const local = try localRef(arena, try arena.dupe(u8, dst));
            if (validLocal(local)) entry.dst = local;
        }
    }
    try map.append(arena, entry);
}

/// git's `get_local_ref`: where a short destination is kept.
fn localRef(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, name, "refs/")) return name;
    if (std.mem.startsWith(u8, name, "heads/") or std.mem.startsWith(u8, name, "tags/") or std.mem.startsWith(u8, name, "remotes/")) {
        return std.mem.concat(arena, u8, &.{ "refs/", name });
    }
    return std.mem.concat(arena, u8, &.{ "refs/heads/", name });
}

fn validLocal(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "refs/") and ref_names.checkFormat(name, .{});
}

/// git's `find_non_local_tags`: remote tags this repository does not have
/// by name, whose object, or what it peels to, is here or is being fetched.
/// With `fetched` set, what is being fetched has already arrived and the
/// tags the map already holds are left out.
fn findNonLocalTags(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote_refs: []const protocol.RemoteRef,
    local: *const LocalIndex,
    out: *std.ArrayList(MapEntry),
    fetched: ?[]const MapEntry,
) Error!void {
    const start = out.items.len;
    // What the map already asks for, as sets, so each remote tag costs a
    // lookup and not a walk.
    var queued: std.StringHashMapUnmanaged(void) = .empty;
    defer queued.deinit(gpa);
    var wanted: Oid.Set = .empty;
    defer wanted.deinit(gpa);
    if (fetched) |entries| {
        for (entries) |entry| {
            if (entry.dst) |dst| try queued.put(gpa, dst, {});
        }
    } else {
        for (out.items[0..start]) |entry| try wanted.put(gpa, entry.oid, {});
    }
    var added: std.StringHashMapUnmanaged(void) = .empty;
    defer added.deinit(gpa);

    for (remote_refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/tags/")) continue;
        // A dumb server's peeled line names the tag before it, whose
        // `peeled` it is.
        if (std.mem.endsWith(u8, ref.name, "^{}")) continue;
        if (ref.unborn) continue;
        if (local.names.contains(ref.name)) continue;
        // After the pack, a tag already queued to be written is not taken
        // twice; before it, git takes a tag the command line named without
        // a place to keep it as well, and so does this.
        if (queued.contains(ref.name) or added.contains(ref.name)) continue;
        // The server's name for it is the local ref's too.
        if (!validLocal(ref.name)) continue;
        var reachable = try repo.objectDatabase().exists(io, ref.oid);
        if (!reachable) {
            if (ref.peeled) |peeled| reachable = try repo.objectDatabase().exists(io, peeled);
        }
        if (!reachable and fetched == null) {
            reachable = wanted.contains(ref.oid) or (if (ref.peeled) |peeled| wanted.contains(peeled) else false);
        }
        if (!reachable) continue;
        const name = try arena.dupe(u8, ref.name);
        try added.put(gpa, name, {});
        try out.append(arena, .{ .name = name, .oid = ref.oid, .dst = name, .force = false, .status = .not_for_merge });
    }
}

/// The local refs by name, each with its value where it is not symbolic.
const LocalIndex = struct {
    names: std.StringHashMapUnmanaged(?Oid) = .empty,

    fn init(gpa: Allocator, listing: *const refs_mod.Store.Listing) Allocator.Error!LocalIndex {
        var index: LocalIndex = .{};
        errdefer index.names.deinit(gpa);
        try index.names.ensureTotalCapacity(gpa, @intCast(listing.entries.len));
        for (listing.entries) |entry| {
            index.names.putAssumeCapacity(entry.name, switch (entry.target) {
                .direct => |oid| oid,
                .symbolic => null,
            });
        }
        return index;
    }

    fn deinit(index: *LocalIndex, gpa: Allocator) void {
        index.names.deinit(gpa);
        index.* = undefined;
    }
};

fn applyNegative(arena: Allocator, map: *std.ArrayList(MapEntry), specs: []const Refspec) Allocator.Error!void {
    _ = arena;
    var kept: usize = 0;
    for (map.items) |entry| {
        if (refspec_mod.excluded(specs, entry.name)) continue;
        map.items[kept] = entry;
        kept += 1;
    }
    map.shrinkRetainingCapacity(kept);
}

/// Names by their bytes, each comparison of two counted.
const CountedNames = struct {
    compared: *usize,

    pub fn hash(_: CountedNames, name: []const u8) u64 {
        return std.hash_map.hashString(name);
    }

    pub fn eql(names: CountedNames, a: []const u8, b: []const u8) bool {
        names.compared.* += 1;
        return std.mem.eql(u8, a, b);
    }
};

/// git's `ref_remove_duplicates`: two entries keeping the same local ref
/// are one entry when they come from the same remote ref, and a refusal
/// when they do not. How many times two names were compared: about as often
/// as a local ref is named twice.
fn removeDuplicates(gpa: Allocator, map: *std.ArrayList(MapEntry)) Error!usize {
    var compared: usize = 0;
    const names: CountedNames = .{ .compared = &compared };
    // Each local ref, to the entry kept for it.
    var taken: std.HashMapUnmanaged([]const u8, usize, CountedNames, std.hash_map.default_max_load_percentage) = .empty;
    defer taken.deinit(gpa);
    var kept: usize = 0;
    for (map.items) |entry| {
        if (entry.dst) |dst| {
            const found = try taken.getOrPutContext(gpa, dst, names);
            if (found.found_existing) {
                const earlier = map.items[found.value_ptr.*];
                if (!std.mem.eql(u8, earlier.name, entry.name) and earlier.status != .ignore and entry.status != .ignore) {
                    return error.ConflictingRefspecs;
                }
                continue;
            }
            found.value_ptr.* = kept;
        }
        map.items[kept] = entry;
        kept += 1;
    }
    map.shrinkRetainingCapacity(kept);
    return compared;
}

/// The remote's boundary commits `tip`'s new history reaches: walked
/// through the commits the pack brought, stopping at what was here before
/// and at this repository's own boundary.
fn rootsReached(arena: Allocator, io: Io, repo: *Repository, tip: Oid, roots: *const Oid.Set, fresh: ?*const pack.Index, boundary: *const Oid.Set) Error![]const Oid {
    var out: std.ArrayList(Oid) = .empty;
    const index = fresh orelse return out.items;
    var seen: Oid.Set = .empty;
    var stack: std.ArrayList(Oid) = .empty;
    const start = (try commitOf(io, repo, tip)) orelse return out.items;
    try stack.append(arena, start);
    while (stack.pop()) |oid| {
        if ((try seen.getOrPut(arena, oid)).found_existing) continue;
        if (roots.contains(oid)) {
            try out.append(arena, oid);
            continue;
        }
        if (boundary.contains(oid) or (try index.find(oid)) == null) continue;
        const found = repo.objectDatabase().read(io, oid) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => continue,
        };
        defer repo.objectDatabase().allocator().free(found.bytes);
        if (found.type != .commit) continue;
        var commit = try object.Commit.parse(arena, repo.objectFormat(), found.bytes);
        defer commit.deinit();
        for (commit.parents) |p| try stack.append(arena, p);
    }
    return out.items;
}

/// What the options ask of the boundary, as the protocol asks it.
fn deepenRequest(repo: *Repository, options: Options) Error!?fetch_pack.Deepen {
    if (options.unshallow) {
        if (repo.objectDatabase().shallow.count() == 0) return error.NotShallow;
        return .{ .depth = 0x7fff_ffff };
    }
    if (options.depth == null and options.deepen == null and options.shallow_since == null and options.shallow_exclude.len == 0) return null;
    return .{
        .depth = options.depth orelse options.deepen,
        .relative = options.deepen != null,
        .since = if (options.shallow_since) |t| gitdate.seconds(t) else null,
        .not = options.shallow_exclude,
    };
}

/// The boundary as a list, for the server.
fn shallowList(arena: Allocator, set: *const Oid.Set) Allocator.Error![]const Oid {
    const list = try arena.alloc(Oid, set.count());
    var it = set.keyIterator();
    var i: usize = 0;
    while (it.next()) |oid| : (i += 1) list[i] = oid.*;
    return list;
}

/// The objects a fetch asks for, and the ref each was advertised as.
const Wants = struct { oids: []const Oid, names: []const []const u8 };

/// The objects to ask for, as git's fetch-pack asks: each advertised ref
/// the map fetches, in the order the server advertised them, whose object
/// is not `had` — one line per ref, so two refs at one commit ask twice.
fn wantsInOrder(arena: Allocator, advertised: []const protocol.RemoteRef, entries: []const MapEntry, had: *const Oid.Set) Allocator.Error!Wants {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |entry| try names.put(arena, entry.name, {});
    var wants: std.ArrayList(Oid) = .empty;
    var want_names: std.ArrayList([]const u8) = .empty;
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (advertised) |ref| {
        if (ref.unborn or !names.contains(ref.name)) continue;
        if ((try listed.getOrPut(arena, ref.name)).found_existing) continue;
        if (had.contains(ref.oid)) continue;
        try wants.append(arena, ref.oid);
        try want_names.append(arena, ref.name);
    }
    // A name no ref advertised — an object named on the command line — is
    // asked for after them.
    for (entries) |entry| {
        if (listed.contains(entry.name)) continue;
        if ((try listed.getOrPut(arena, entry.name)).found_existing) continue;
        if (had.contains(entry.oid)) continue;
        try wants.append(arena, entry.oid);
        try want_names.append(arena, entry.name);
    }
    assert.invariant(wants.items.len == want_names.items.len, "each want is appended with its name");
    return .{ .oids = wants.items, .names = want_names.items };
}

fn isCommitish(io: Io, repo: *Repository, oid: Oid) Error!bool {
    if (!try repo.objectDatabase().exists(io, oid)) return false;
    return try commitOf(io, repo, oid) != null;
}

const Decision = struct {
    old: ?Oid,
    result: Update.Result,
    /// The reflog's `<what happened>`, or `null` when the ref is not
    /// written.
    message: ?[]const u8,
};

/// git's `update_local_ref`: what happens to `dst`.
fn decide(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    entry: MapEntry,
    dst: []const u8,
    force: bool,
    local: *const LocalIndex,
) Error!Decision {
    var old: ?Oid = null;
    if (local.names.get(dst)) |value| {
        if (value) |oid| {
            old = oid;
        } else if (try repo.refStore().resolve(gpa, io, dst)) |resolved| {
            gpa.free(resolved.name);
            old = resolved.oid;
        }
    }
    const current = old orelse {
        const message = if (std.mem.startsWith(u8, entry.name, "refs/tags/"))
            "storing tag"
        else if (std.mem.startsWith(u8, entry.name, "refs/heads/"))
            "storing head"
        else
            "storing ref";
        return .{ .old = null, .result = .created, .message = message };
    };
    if (current.eql(entry.oid)) return .{ .old = old, .result = .up_to_date, .message = null };
    if (std.mem.startsWith(u8, dst, "refs/tags/")) {
        if (force or entry.force) return .{ .old = old, .result = .tag_updated, .message = "updating tag" };
        return .{ .old = old, .result = .rejected_would_clobber_tag, .message = null };
    }
    const old_commit = try commitOf(io, repo, current);
    const new_commit = try commitOf(io, repo, entry.oid);
    if (old_commit == null or new_commit == null) {
        const message = if (std.mem.startsWith(u8, entry.name, "refs/tags/"))
            "storing tag"
        else if (std.mem.startsWith(u8, entry.name, "refs/heads/"))
            "storing head"
        else
            "storing ref";
        return .{ .old = old, .result = .created, .message = message };
    }
    if (try rev_walk.isAncestor(gpa, io, repo.objectDatabase(), .{ .ancestor = old_commit.?, .descendant = new_commit.? }, .{})) {
        return .{ .old = old, .result = .fast_forward, .message = "fast-forward" };
    }
    if (force or entry.force) return .{ .old = old, .result = .forced, .message = "forced-update" };
    return .{ .old = old, .result = .rejected_non_fast_forward, .message = null };
}

/// The commit `oid` is or peels to, or `null` when it names something else
/// or nothing this repository has.
fn commitOf(io: Io, repo: *Repository, oid: Oid) Error!?Oid {
    return repo.objectDatabase().peelTo(io, oid, .commit) catch |err| switch (err) {
        error.ObjectNotFound => null,
        else => |e| e,
    };
}

/// `branch 'main' of <url>`, `tag 'v1' of <url>`, or just the URL for
/// `HEAD`, with the URL's trailing slashes and `.git` taken off, as git's
/// `store_updated_refs` writes it.
fn describe(arena: Allocator, name: []const u8, url: []const u8) Allocator.Error![]const u8 {
    var kind: []const u8 = "";
    var what: []const u8 = name;
    if (std.mem.eql(u8, name, "HEAD")) {
        what = "";
    } else if (std.mem.startsWith(u8, name, "refs/heads/")) {
        kind = "branch";
        what = name["refs/heads/".len..];
    } else if (std.mem.startsWith(u8, name, "refs/tags/")) {
        kind = "tag";
        what = name["refs/tags/".len..];
    } else if (std.mem.startsWith(u8, name, "refs/remotes/")) {
        kind = "remote-tracking branch";
        what = name["refs/remotes/".len..];
    }
    // git's own arithmetic, including its off-by-one: a `.git` is taken
    // off only when more than four bytes are left before the last one.
    var end = url.len;
    while (end > 0 and url[end - 1] == '/') end -= 1;
    const last = @as(isize, @intCast(end)) - 1;
    if (last > 4 and std.mem.eql(u8, url[end - 4 .. end], ".git")) end -= 4;

    var out: std.ArrayList(u8) = .empty;
    if (what.len != 0) {
        if (kind.len != 0) try out.print(arena, "{s} ", .{kind});
        try out.print(arena, "'{s}' of ", .{what});
    }
    for (url[0..end]) |c| {
        if (c == '\n') try out.appendSlice(arena, "\\n") else try out.append(arena, c);
    }
    return out.items;
}

fn writeFetchHead(gpa: Allocator, io: Io, repo: *Repository, entries: []const HeadEntry, append: bool) Error!void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (entries) |entry| {
        text.writer.print("{f}\t{s}\t{s}\n", .{
            entry.oid,
            if (entry.for_merge) "" else "not-for-merge",
            entry.description,
        }) catch return error.OutOfMemory;
    }
    const fetch_head = repo.refStore().special();
    if (append) return fetch_head.append(gpa, io, .fetch_head, text.written());
    try fetch_head.write(gpa, io, .fetch_head, text.written());
}

/// git's `set_head`: `refs/remotes/<name>/HEAD` made, or under `always`
/// moved, to name the remote-tracking branch of the one branch the remote's
/// `HEAD` is, by its symbolic ref or else by the one branch at its object;
/// in a bare mirror, `HEAD` itself, to the branch. Nothing where there is no
/// one branch, or no remote-tracking branch of it.
fn setRemoteHead(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    remote_refs: []const protocol.RemoteRef,
    follow: Follow,
    options: Options,
) Error!void {
    const name = remote.name.?;
    const head_name = remoteHeadBranch(remote_refs) orelse return;
    const mirror = repo.isBare() and remote.mirror;
    const local_head = if (mirror) "HEAD" else try gpa.print("refs/remotes/{s}/HEAD", .{name});
    defer if (!mirror) gpa.free(local_head);
    const target = try (if (mirror)
        gpa.print("refs/heads/{s}", .{head_name})
    else
        gpa.print("refs/remotes/{s}/{s}", .{ name, head_name }));
    defer gpa.free(target);
    if (!mirror) {
        const resolved = try repo.refStore().resolve(gpa, io, target) orelse return;
        gpa.free(resolved.name);
    }
    const create_only = if (follow == .always) false else !mirror;

    // What it named before: a branch, or an object.
    const before = try repo.refStore().read(gpa, io, local_head);
    defer if (before) |b| switch (b) {
        .symbolic => |t| gpa.free(t),
        .direct => {},
    };
    if (!create_only or before == null) {
        var tx = repo.beginRefs(options.hooks);
        defer tx.deinit(io);
        try tx.change(local_head, .{ .symbolic = target }, .any, .{ .no_deref = true });
        tx.commit(io, .{ .who = options.who, .message = "fetch", .policy = repo.reflogPolicy() }) catch |err| switch (err) {
            // git's fetch goes on when this ref cannot be made.
            error.HookRejected => return,
            else => |e| return e,
        };
    } else if (options.hooks) |runner| {
        // git finds that it is there by preparing to create it, which its
        // hook is told as `preparing` and nothing after.
        var tx = repo.beginRefs(runner);
        defer tx.deinit(io);
        try tx.change(local_head, .{ .symbolic = target }, .must_not_exist, .{ .no_deref = true });
        if (tx.prepare(io)) |_| {} else |err| switch (err) {
            error.RefAlreadyExists => {},
            error.HookRejected => return,
            else => |e| return e,
        }
    }

    const no_warn = switch (follow) {
        .warn => |branch| branch,
        else => return,
    };
    if (no_warn) |branch| if (std.mem.eql(u8, branch, head_name)) return;
    const was = before orelse return;
    var hex: [hash.max_hex_len]u8 = undefined;
    switch (was) {
        .symbolic => |old| {
            const prefix = "refs/remotes/";
            if (!std.mem.startsWith(u8, old, prefix)) return;
            const rest = old[prefix.len..];
            if (!std.mem.startsWith(u8, rest, name) or rest.len <= name.len or rest[name.len] != '/') return;
            const old_head = rest[name.len + 1 ..];
            if (std.mem.eql(u8, old_head, head_name)) return;
            try warning.note(options.warnings, .{ .remote_head_differs = .{ .remote = name, .head = head_name, .local = old_head } });
        },
        .direct => |oid| try warning.note(options.warnings, .{ .remote_head_detached = .{ .remote = name, .head = head_name, .oid = oid.hex(&hex) } }),
    }
}

/// The branch, without `refs/heads/`, the remote's `HEAD` is: the one its
/// symbolic ref names among its branches, else the one branch at its
/// object; `null` for none or several. git's `guess_remote_head` over every
/// branch.
fn remoteHeadBranch(remote_refs: []const protocol.RemoteRef) ?[]const u8 {
    const head = for (remote_refs) |ref| {
        if (std.mem.eql(u8, ref.name, "HEAD")) break ref;
    } else return null;
    if (head.symref_target) |target| {
        if (!std.mem.startsWith(u8, target, "refs/heads/")) return null;
        for (remote_refs) |ref| if (std.mem.eql(u8, ref.name, target)) return target["refs/heads/".len..];
        return null;
    }
    var found: ?[]const u8 = null;
    for (remote_refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/heads/") or !ref.oid.eql(head.oid)) continue;
        if (found != null) return null;
        found = ref.name["refs/heads/".len..];
    }
    return found;
}

const builtin = @import("builtin");
const testing = std.testing;
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");

/// The identity a test's reflog entries are written as.
const test_who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = 1_700_000_000,
    .offset_minutes = 0,
};

/// Two repositories set up alike, one fetched into by git and one by relic,
/// so that what each leaves can be compared.
const Twins = struct {
    source: testgit.Repo,
    source_path: []u8,
    by_git: testgit.Repo,
    by_relic: testgit.Repo,

    fn init(gpa: Allocator, io: Io, commits: usize) !Twins {
        var source = try testremote.historyRepo(gpa, io, commits);
        errdefer source.deinit();
        const source_path = try testremote.absolutePath(gpa, io, source.dir);
        errdefer gpa.free(source_path);
        var by_git = try testgit.Repo.init(gpa, io, &.{});
        errdefer by_git.deinit();
        var by_relic = try testgit.Repo.init(gpa, io, &.{});
        errdefer by_relic.deinit();
        for ([_]*testgit.Repo{ &by_git, &by_relic }) |twin| {
            try twin.addRemote(io, "origin", source_path);
            try twin.setConfig(io, "branch.main.remote", "origin");
            try twin.setConfig(io, "branch.main.merge", "refs/heads/main");
        }
        return .{ .source = source, .source_path = source_path, .by_git = by_git, .by_relic = by_relic };
    }

    fn deinit(t: *Twins, gpa: Allocator) void {
        t.source.deinit();
        gpa.free(t.source_path);
        t.by_git.deinit();
        t.by_relic.deinit();
        t.* = undefined;
    }

    /// Run `git fetch <args>` in the one twin and `fetch` with `options` in
    /// the other, and check they left the same refs, the same reflog
    /// messages and the same `FETCH_HEAD`.
    fn fetchBoth(t: *Twins, gpa: Allocator, io: Io, git_args: []const []const u8, options: Options) !Outcome {
        return t.fetchBothFrom(gpa, io, "origin", git_args, options);
    }

    /// `fetchBoth` from `remote`, which `git_args` name for git.
    fn fetchBothFrom(t: *Twins, gpa: Allocator, io: Io, remote: []const u8, git_args: []const []const u8, options: Options) !Outcome {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "fetch");
        try argv.appendSlice(gpa, git_args);
        t.by_git.report_failures = false;
        const git_failed = if (t.by_git.exec(io, argv.items)) false else |_| true;

        var repo = try Repository.open(gpa, io, t.by_relic.dir, .{});
        defer repo.deinit(io);
        var opts = options;
        opts.who = test_who;
        var outcome = try fetch(gpa, io, &repo, remote, opts);
        errdefer outcome.deinit();
        try expect.equal(git_failed, outcome.anyRejected());

        try expectSameRefs(gpa, io, &t.by_git, &t.by_relic);
        const theirs = t.by_git.readFile(io, ".git/FETCH_HEAD") catch try gpa.dupe(u8, "");
        defer gpa.free(theirs);
        const ours = t.by_relic.readFile(io, ".git/FETCH_HEAD") catch try gpa.dupe(u8, "");
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        try t.by_relic.exec(io, &.{ "fsck", "--strict", "--no-dangling" });
        return outcome;
    }
};

/// Every ref the two repositories hold, with its value and its target, and
/// every reflog's messages, the same.
fn expectSameRefs(gpa: Allocator, io: Io, a: *testgit.Repo, b: *testgit.Repo) !void {
    const format = "--format=%(refname) %(objectname) %(symref)";
    const refs_a = try a.run(io, &.{ "for-each-ref", format });
    defer gpa.free(refs_a);
    const refs_b = try b.run(io, &.{ "for-each-ref", format });
    defer gpa.free(refs_b);
    try testing.expectEqualStrings(refs_a, refs_b);

    var lines = std.mem.tokenizeScalar(u8, refs_a, '\n');
    while (lines.next()) |line| {
        const name = line[0..std.mem.findScalar(u8, line, ' ').?];
        const log_path = try gpa.print(".git/logs/{s}", .{name});
        defer gpa.free(log_path);
        const log_a = a.readFile(io, log_path) catch try gpa.dupe(u8, "");
        defer gpa.free(log_a);
        const log_b = b.readFile(io, log_path) catch try gpa.dupe(u8, "");
        defer gpa.free(log_b);
        // Who and when differ — relic writes the caller's clock — and the
        // rest of each line is the same.
        var entries_a = std.mem.tokenizeScalar(u8, log_a, '\n');
        var entries_b = std.mem.tokenizeScalar(u8, log_b, '\n');
        while (true) {
            const ea = entries_a.next();
            const eb = entries_b.next();
            if (ea == null and eb == null) break;
            if (ea == null or eb == null) {
                // One log is longer: the two shown whole are the failure.
                try testing.expectEqualStrings(log_a, log_b);
                return error.TestUnexpectedResult;
            }
            try testing.expectEqualStrings(ea.?[0..81], eb.?[0..81]);
            const tab_a = std.mem.findScalar(u8, ea.?, '\t') orelse ea.?.len;
            const tab_b = std.mem.findScalar(u8, eb.?, '\t') orelse eb.?.len;
            try testing.expectEqualStrings(ea.?[tab_a..], eb.?[tab_b..]);
        }
    }
}

test "a malformed feature.experimental or unpack limit is refused, as git dies on it, where the default was taken" {
    const gpa = testing.allocator;
    var experimental = try config_mod.Config.parseText(gpa, "[feature]\n\texperimental = maybe\n", .local);
    defer experimental.deinit();
    try expect.failure(error.NotABoolean, negotiationAlgorithm(&experimental));
    for ([_][]const u8{ "[fetch]\n\tunpackLimit = lots\n", "[transfer]\n\tunpackLimit = lots\n" }) |text| {
        var config = try config_mod.Config.parseText(gpa, text, .local);
        defer config.deinit();
        try expect.failure(error.NotAnInteger, unpackLimit(&config));
    }
}

test "a ref a server names as no ref may be named is kept nowhere: not as a tag followed, nor where the configured refspecs would keep it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    try here.addRemote(io, "origin", "elsewhere");
    try here.exec(io, &.{ "config", "--add", "remote.origin.fetch", "refs/heads/v*:refs/odd/*" });
    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    var remote = try remote_mod.Remote.get(gpa, repo.configuration(), repo.objectFormat(), "origin");
    defer remote.deinit();
    const tip: Oid = try .parse(.sha1, "1111111111111111111111111111111111111111");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var listed: protocol.RefList = .{ .arena = .init(gpa), .refs = &.{
        .{ .name = "refs/heads/main", .oid = tip },
        .{ .name = "refs/heads/v.1", .oid = tip },
        .{ .name = "refs/heads/x..y", .oid = tip },
        .{ .name = "refs/tags/a..b", .oid = tip },
        .{ .name = "refs/tags/good", .oid = tip },
        .{ .name = "refs/tags/x.lock", .oid = tip },
    } };
    defer listed.deinit();
    var no_refs = try repo.refStore().list(gpa, io, "refs/");
    defer no_refs.deinit();
    var local = try LocalIndex.init(gpa, &no_refs);
    defer local.deinit(gpa);
    for ([_][]const []const u8{ &.{}, &.{"refs/heads/v.1:refs/heads/kept"} }) |given| {
        var branch_config: ?remote_mod.Branch = null;
        defer if (branch_config) |*b| b.deinit();
        const asked = try askedRefspecs(arena, gpa, io, &repo, &remote, given, false, &branch_config);
        const planned = try refMap(arena, gpa, io, &repo, &remote, &listed, asked, .auto, &local);
        var good = false;
        for (planned.map.items) |entry| {
            const dst = entry.dst orelse continue;
            try testing.expect(validLocal(dst));
            if (std.mem.eql(u8, dst, "refs/tags/good")) good = true;
        }
        try testing.expect(good);
    }
}

test "one local ref is kept from one remote ref, and refs kept apart are not compared with each other" {
    const gpa = testing.allocator;
    const oid: Oid = try .parse(.sha1, "1111111111111111111111111111111111111111");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 1000, 2000 }) |refs| {
        var map: std.ArrayList(MapEntry) = .empty;
        for (0..refs) |i| {
            const name = try arena.print("refs/heads/topic/{d:0>4}", .{i});
            try map.append(arena, .{ .name = name, .oid = oid, .dst = try arena.print("refs/remotes/origin/topic/{d:0>4}", .{i}), .force = true, .status = .not_for_merge });
        }
        const compared = try removeDuplicates(gpa, &map);
        try expect.equal(refs, map.items.len);
        try testing.expect(compared <= refs);
    }

    const Case = struct { name: []const u8, status: HeadStatus, left: ?usize };
    for ([_]Case{
        // The same remote ref again, and one the command line did not name.
        .{ .name = "refs/heads/a", .status = .merge, .left = 2 },
        .{ .name = "refs/heads/b", .status = .ignore, .left = 2 },
        .{ .name = "refs/heads/b", .status = .merge, .left = null },
    }) |case| {
        var map: std.ArrayList(MapEntry) = .empty;
        try map.append(arena, .{ .name = "refs/heads/a", .oid = oid, .dst = "refs/heads/kept", .force = false, .status = .merge });
        try map.append(arena, .{ .name = case.name, .oid = oid, .dst = "refs/heads/kept", .force = true, .status = case.status });
        // One kept nowhere is never one of two.
        try map.append(arena, .{ .name = "refs/heads/a", .oid = oid, .dst = null, .force = false, .status = .merge });
        if (case.left) |left| {
            _ = try removeDuplicates(gpa, &map);
            try expect.equal(left, map.items.len);
            try testing.expect(!map.items[0].force);
        } else try expect.failure(error.ConflictingRefspecs, removeDuplicates(gpa, &map));
    }
}

test "a fetch from a local repository leaves what git fetch leaves: refs, logs and FETCH_HEAD" {
    const gpa = testing.allocator;
    const io = testing.io;
    // git fetch sets refs/remotes/<remote>/HEAD, when it is missing, from 2.48 on.
    var twins = try Twins.init(gpa, io, 4);
    defer twins.deinit(gpa);

    var first = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer first.deinit();
    try testing.expect(first.objects > 0);

    // More history, a branch rewritten, a new tag below a tip: the second
    // fetch fast-forwards one ref, forces another, and follows the tag.
    try testremote.addCommits(gpa, io, &twins.source, 10, 3);
    try twins.source.exec(io, &.{ "tag", "-a", "later", "-m", "later", "HEAD~1" });
    try twins.source.exec(io, &.{ "checkout", "-q", "side" });
    try twins.source.exec(io, &.{ "commit", "-q", "--amend", "-m", "rewritten" });
    try twins.source.exec(io, &.{ "checkout", "-q", "main" });
    var second = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer second.deinit();
    var saw_forced = false;
    var saw_fast_forward = false;
    for (second.updates) |u| {
        if (u.result == .forced) saw_forced = true;
        if (u.result == .fast_forward) saw_fast_forward = true;
    }
    try testing.expect(saw_forced and saw_fast_forward);

    // Nothing new: nothing fetched, and FETCH_HEAD still written.
    var third = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer third.deinit();
    try expect.equal(@as(u32, 0), third.objects);
}

test "git 2.56, followRemoteHEAD and fetch.followRemoteHEAD do with refs/remotes/origin/HEAD what git fetch does, and say what it says" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct {
        /// Settings for both repositories, `name=value`.
        config: []const []const u8,
        /// What `refs/remotes/origin/HEAD` is before the fetch: a branch of
        /// origin's, `@` for the object `side` is at, or none.
        before: ?[]const u8,
        /// What git prints, and relic notes.
        said: ?[]const u8 = null,
        unknown: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .config = &.{"remote.origin.followRemoteHEAD=warn"}, .before = "side", .said = "'HEAD' at 'origin' is 'main', but we have 'side' locally." },
        .{ .config = &.{"remote.origin.followRemoteHEAD=warn-if-not-main"}, .before = "side" },
        .{ .config = &.{"remote.origin.followRemoteHEAD=warn"}, .before = "@", .said = "'HEAD' at 'origin' is 'main', but we have a detached HEAD pointing to '" },
        .{ .config = &.{"remote.origin.followRemoteHEAD=always"}, .before = "side" },
        .{ .config = &.{"fetch.followRemoteHEAD=always"}, .before = "side" },
        .{ .config = &.{ "fetch.followRemoteHEAD=always", "remote.origin.followRemoteHEAD=create" }, .before = "side" },
        .{ .config = &.{"fetch.followRemoteHEAD=never"}, .before = null },
        .{ .config = &.{ "fetch.followRemoteHEAD=never", "remote.origin.followRemoteHEAD=create" }, .before = null },
        .{ .config = &.{"fetch.followRemoteHEAD=warn"}, .before = "side", .said = "'HEAD' at 'origin' is 'main', but we have 'side' locally." },
        .{ .config = &.{"remote.origin.followRemoteHEAD=sometimes"}, .before = null, .unknown = "unrecognized followRemoteHEAD value 'sometimes' ignored" },
        .{ .config = &.{"fetch.followRemoteHEAD=often"}, .before = null, .unknown = "unrecognized fetch.followRemoteHEAD value 'often' ignored" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}, before {?s}\n", .{ case.config[0], case.before });
        var twins = try Twins.init(gpa, io, 3);
        defer twins.deinit(gpa);
        var first = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
        first.deinit();
        for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
            if (case.before) |before| {
                if (std.mem.eql(u8, before, "@")) {
                    const side = try twin.line(io, &.{ "rev-parse", "refs/remotes/origin/side" });
                    defer gpa.free(side);
                    try twin.exec(io, &.{ "update-ref", "--no-deref", "refs/remotes/origin/HEAD", side });
                } else {
                    const target = try gpa.print("refs/remotes/origin/{s}", .{before});
                    defer gpa.free(target);
                    try twin.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", target });
                }
            } else try twin.exec(io, &.{ "update-ref", "-d", "--no-deref", "refs/remotes/origin/HEAD" });
            for (case.config) |setting| {
                const eq = std.mem.findScalar(u8, setting, '=').?;
                try twin.setConfig(io, setting[0..eq], setting[eq + 1 ..]);
            }
        }
        const printed = try twins.by_git.run(io, &.{ "fetch", "origin" });
        defer gpa.free(printed);

        var said: warning.Warnings = .init(gpa);
        defer said.deinit();
        {
            var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
            defer repo.deinit(io);
            var outcome = try fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .warnings = &said });
            outcome.deinit();
        }
        try expectSameRefs(gpa, io, &twins.by_git, &twins.by_relic);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var notes: std.ArrayList(u8) = .empty;
        for (said.items.items) |w| try notes.print(arena_state.allocator(), "{s}\n", .{try w.message(arena_state.allocator())});
        if (case.said) |line| {
            try testing.expect(std.mem.startsWith(u8, printed, line));
            try testing.expectEqualStrings(printed, notes.items);
        } else if (case.unknown) |line| {
            try testing.expectEqualStrings("", printed);
            try testing.expectEqualStrings(line, std.mem.trimEnd(u8, notes.items, "\n"));
        } else {
            try testing.expectEqualStrings("", printed);
            try testing.expectEqualStrings("", notes.items);
        }
    }
}

test "named refspecs, pruning and every tag are what git makes of them" {
    const gpa = testing.allocator;
    const io = testing.io;
    // Which fetches set refs/remotes/<remote>/HEAD is git 2.50's: 2.48 and
    // 2.49 set it on a fetch this one does not.
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);

    var named = try twins.fetchBoth(gpa, io, &.{ "origin", "main:refs/heads/copy", "side", "refs/tags/old" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{ "main:refs/heads/copy", "side", "refs/tags/old" },
        .reflog_action = "fetch origin main:refs/heads/copy side refs/tags/old",
    });
    defer named.deinit();

    try twins.source.exec(io, &.{ "branch", "gone" });
    var with_gone = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer with_gone.deinit();
    try twins.source.exec(io, &.{ "branch", "-D", "gone" });
    try twins.source.exec(io, &.{ "tag", "extra", "HEAD~2" });
    var pruned = try twins.fetchBoth(gpa, io, &.{ "--prune", "--tags", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .prune = true,
        .tags = .all,
        .reflog_action = "fetch --prune --tags origin",
    });
    defer pruned.deinit();
    try expect.equal(@as(usize, 1), pruned.pruned.len);
    try testing.expectEqualStrings("refs/remotes/origin/gone", pruned.pruned[0]);

    // All or none, each ref with its own log line.
    try testremote.addCommits(gpa, io, &twins.source, 20, 1);
    try twins.source.exec(io, &.{ "branch", "-f", "side", "HEAD" });
    var atomic = try twins.fetchBoth(gpa, io, &.{ "--atomic", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .atomic = true,
        .reflog_action = "fetch --atomic origin",
    });
    defer atomic.deinit();
}

test "a fetch from a URL prunes as fetch.prune and fetch.pruneTags say, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);
    const url = twins.source_path;
    const every_branch = "+refs/heads/*:refs/remotes/there/*";
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.setConfig(io, "fetch.prune", "true");
    try twins.source.exec(io, &.{ "branch", "gone" });
    var with_gone = try twins.fetchBothFrom(gpa, io, url, &.{ url, every_branch }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{every_branch} });
    with_gone.deinit();
    try twins.source.exec(io, &.{ "branch", "-D", "gone" });
    // Tags are pruned where no refspec is named, and kept where one is.
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
        try twin.setConfig(io, "fetch.pruneTags", "true");
        try twin.exec(io, &.{ "tag", "only-here", "refs/remotes/there/main" });
    }
    var pruned = try twins.fetchBothFrom(gpa, io, url, &.{ url, every_branch }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{every_branch} });
    defer pruned.deinit();
    try expect.equal(@as(usize, 1), pruned.pruned.len);
    try testing.expectEqualStrings("refs/remotes/there/gone", pruned.pruned[0]);
    var tags = try twins.fetchBothFrom(gpa, io, url, &.{url}, .{ .means = .none, .hooks = null, .who = test_who });
    defer tags.deinit();
    try expect.equal(@as(usize, 1), tags.pruned.len);
    try testing.expectEqualStrings("refs/tags/only-here", tags.pruned[0]);

    // Refspecs kept for the URL are fetched and pruned beside the tags.
    const slash = if (builtin.target.os.tag == .windows) "/" else "";
    const kept = try gpa.print("file://{s}{s}", .{ slash, twins.source_path });
    defer gpa.free(kept);
    const key = try gpa.print("remote.{s}.fetch", .{kept});
    defer gpa.free(key);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
        try twin.setConfig(io, key, "+refs/heads/*:refs/remotes/kept/*");
        try twin.exec(io, &.{ "update-ref", "refs/remotes/kept/gone", "refs/remotes/there/main" });
        try twin.exec(io, &.{ "tag", "only-here", "refs/remotes/there/main" });
    }
    var beside = try twins.fetchBothFrom(gpa, io, kept, &.{kept}, .{ .means = .none, .hooks = null, .who = test_who });
    defer beside.deinit();
    try expect.equal(@as(usize, 2), beside.pruned.len);
}

test "a non-fast-forward and a moved tag are refused as git refuses them, and forced as git forces them" {
    const gpa = testing.allocator;
    const io = testing.io;
    // git fetch sets refs/remotes/<remote>/HEAD, when it is missing, from 2.48 on.
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
        try twin.setConfig(io, "remote.origin.fetch", "refs/heads/*:refs/remotes/origin/*");
    }
    var first = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer first.deinit();

    try twins.source.exec(io, &.{ "checkout", "-q", "side" });
    try twins.source.exec(io, &.{ "commit", "-q", "--amend", "-m", "rewritten" });
    try twins.source.exec(io, &.{ "checkout", "-q", "main" });
    try twins.source.exec(io, &.{ "tag", "-f", "-a", "v1", "-m", "moved", "HEAD~1" });
    var refused = try twins.fetchBoth(gpa, io, &.{ "--tags", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .tags = .all,
        .reflog_action = "fetch --tags origin",
    });
    defer refused.deinit();
    var non_ff = false;
    var clobber = false;
    for (refused.updates) |u| {
        if (u.result == .rejected_non_fast_forward) non_ff = true;
        if (u.result == .rejected_would_clobber_tag) clobber = true;
    }
    try testing.expect(non_ff and clobber);

    var forced = try twins.fetchBoth(gpa, io, &.{ "--tags", "--force", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .tags = .all,
        .force = true,
        .reflog_action = "fetch --tags --force origin",
    });
    defer forced.deinit();
    try testing.expect(!forced.anyRejected());
}

test "an atomic fetch with a refused update writes no ref and prunes none, as git fetch --atomic does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
        try twin.setConfig(io, "remote.origin.fetch", "refs/heads/*:refs/remotes/origin/*");
    }
    try twins.source.exec(io, &.{ "branch", "gone" });
    var first = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer first.deinit();

    // One branch moves on, one is rewritten and one is gone.
    try testremote.addCommits(gpa, io, &twins.source, 10, 1);
    try twins.source.exec(io, &.{ "branch", "-D", "gone" });
    try twins.source.exec(io, &.{ "checkout", "-q", "side" });
    try twins.source.exec(io, &.{ "commit", "-q", "--amend", "-m", "rewritten" });
    try twins.source.exec(io, &.{ "checkout", "-q", "main" });
    var appended = try twins.fetchBoth(gpa, io, &.{ "--atomic", "--prune", "--append", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .atomic = true,
        .prune = true,
        .append = true,
    });
    defer appended.deinit();
    var refused = try twins.fetchBoth(gpa, io, &.{ "--atomic", "--prune", "origin" }, .{ .means = .none, .hooks = null, .who = test_who, .atomic = true, .prune = true });
    defer refused.deinit();
    for ([_]*const Outcome{ &appended, &refused }) |outcome| {
        try testing.expect(outcome.anyRejected());
        try expect.equal(@as(usize, 0), outcome.pruned.len);
        try expect.equal(@as(usize, 0), outcome.fetch_head.len);
    }
    const gone = try twins.by_relic.line(io, &.{ "rev-parse", "--verify", "refs/remotes/origin/gone" });
    gpa.free(gone);

    // Nothing refused, the refs are written and the stale one pruned.
    var forced = try twins.fetchBoth(gpa, io, &.{ "--atomic", "--prune", "--force", "origin" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .atomic = true,
        .prune = true,
        .force = true,
        .reflog_action = "fetch --atomic --prune --force origin",
    });
    defer forced.deinit();
    try expect.equal(@as(usize, 1), forced.pruned.len);
    try testing.expectEqualStrings("refs/remotes/origin/gone", forced.pruned[0]);
}

/// The objects of `main` in `twins`' source but for some of them, put into
/// both twins with no ref, as a transfer cut short leaves them: without the
/// tip's parents, or without one file.
fn leaveBehind(twins: *Twins, gpa: Allocator, io: Io, without: enum { parents, file }) !void {
    const listed = try twins.source.run(io, switch (without) {
        .parents => &.{ "rev-list", "--objects", "--no-object-names", "-1", "main" },
        .file => &.{ "rev-list", "--objects", "--no-object-names", "main" },
    });
    defer gpa.free(listed);
    const file = try twins.source.line(io, &.{ "rev-parse", "main:src/a.txt" });
    defer gpa.free(file);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (lines.next()) |name| {
        if (without == .file and std.mem.eql(u8, name, file)) continue;
        try names.print(gpa, "{s}\n", .{name});
    }
    const packed_objects = try testremote.gitInput(gpa, io, twins.source.dir, &.{ "pack-objects", "--stdout", "-q" }, names.items);
    defer gpa.free(packed_objects);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
        const out = try testremote.gitInput(gpa, io, twin.dir, &.{ "unpack-objects", "-q" }, packed_objects);
        gpa.free(out);
    }
}

test "a tip that is here without everything below it is asked for again, as git fetch asks for it" {
    const gpa = testing.allocator;
    const io = testing.io;
    inline for (.{ .parents, .file }) |without| {
        var twins = try Twins.init(gpa, io, 3);
        defer twins.deinit(gpa);
        try leaveBehind(&twins, gpa, io, without);
        // `fetchBoth` has git check that nothing is missing.
        var outcome = try twins.fetchBoth(gpa, io, &.{ "--no-tags", "origin", "main:refs/remotes/origin/main" }, .{
            .means = .none,
            .hooks = null,
            .who = test_who,
            .tags = .none,
            .refspecs = &.{"main:refs/remotes/origin/main"},
            .reflog_action = "fetch --no-tags origin main:refs/remotes/origin/main",
        });
        defer outcome.deinit();
        try testing.expect(outcome.objects != 0);
    }
}

test "a fetch of a tip here without everything below it writes no ref when the remote cannot send the rest" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);
    try leaveBehind(&twins, gpa, io, .file);
    const file = try twins.source.line(io, &.{ "rev-parse", "main:src/a.txt" });
    defer gpa.free(file);
    const path = try gpa.print(".git/objects/{s}/{s}", .{ file[0..2], file[2..] });
    defer gpa.free(path);
    try twins.source.dir.deleteFile(io, path);

    var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
    defer repo.deinit(io);
    if (fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .tags = .none })) |fetched| {
        var outcome = fetched;
        outcome.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    const refs = try twins.by_relic.run(io, &.{"for-each-ref"});
    defer gpa.free(refs);
    try testing.expectEqualStrings("", refs);
}

test "stale refs whose names differ by case alone are pruned together, on a file system that folds case too" {
    const gpa = testing.allocator;
    const io = testing.io;
    var here = try testremote.historyRepo(gpa, io, 1);
    defer here.deinit();
    const tip = try here.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(tip);
    const packed_refs = try gpa.print("# pack-refs with: peeled fully-peeled sorted \n{s} refs/remotes/origin/Topic\n{s} refs/remotes/origin/topic\n", .{ tip, tip });
    defer gpa.free(packed_refs);
    try here.writeFile(io, ".git/packed-refs", packed_refs);
    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    const oid: Oid = try .parse(.sha1, tip);
    try pruneStale(io, &repo, &.{
        .{ .name = "refs/remotes/origin/Topic", .oid = oid },
        .{ .name = "refs/remotes/origin/topic", .oid = oid },
    }, null);
    var left = try repo.refStore().list(gpa, io, "refs/remotes/");
    defer left.deinit();
    try expect.equal(@as(usize, 0), left.entries.len);
}

test "the branch a working tree has checked out is not fetched into" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 2);
    defer twins.deinit(gpa);
    try twins.by_relic.writeFile(io, "local.txt", "local\n");
    try twins.by_relic.exec(io, &.{ "add", "-A" });
    try twins.by_relic.exec(io, &.{ "commit", "-q", "-m", "local" });
    var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.WouldUpdateCheckedOutBranch, fetch(gpa, io, &repo, "origin", .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"+main:main"},
    }));
    // git refuses the same.
    twins.by_relic.report_failures = false;
    try expect.failure(error.GitFailed, twins.by_relic.exec(io, &.{ "fetch", "origin", "+main:main" }));
}

test "fetches beside each other each name a missing object of their own" {
    const gpa = testing.allocator;
    var named: Oid = .zero(.sha1);
    const options: Options = .{ .means = .none, .hooks = null, .who = test_who, .missing = &named };
    var beside: [3]Apart = .{ .{}, .{}, .{} };
    defer for (&beside) |*a| a.deinit();
    const one = try beside[0].options(gpa, options);
    const other = try beside[1].options(gpa, options);
    try testing.expect(one.missing.? != other.missing.? and one.missing.? != &named and other.missing.? != &named);
    const lost = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    one.missing.?.* = lost;
    for (&beside) |*a| try a.merge(options);
    try expect.equal(lost, named);
}

test "a boundary no memory is left for stays the one that was there" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const edge = try Oid.parse(.sha1, "1111111111111111111111111111111111111111");
    try repo.objectDatabase().shallow.put(gpa, edge, {});
    var old = try repo.objectDatabase().shallow.clone(gpa);
    defer old.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    try expect.failure(error.OutOfMemory, settleRemoteRoots(arena.allocator(), failing.allocator(), io, &repo, .{
        .fresh = null,
        .passes = .{ &.{}, &.{} },
        .remote_roots = &.{edge},
        .old_boundary = &old,
        .update_shallow = true,
    }));
    try testing.expect(repo.objectDatabase().isShallow(edge));
}

test "a branch a rebase or a bisection holds is not fetched into, as git fetch refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 3);
    defer twins.deinit(gpa);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.exec(io, &.{ "fetch", "-q", "origin" });
    const to_topic: Options = .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"+main:topic"} };
    for ([_]enum { rebase, bisect }{ .rebase, .bisect }) |held| {
        for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| {
            try twin.exec(io, &.{ "checkout", "-q", "-B", "topic", "origin/main" });
            switch (held) {
                .rebase => {
                    try twin.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "topic" });
                    var env = try twin.environMap().clone(gpa);
                    defer env.deinit();
                    try env.put("GIT_SEQUENCE_EDITOR", "echo break >");
                    twin.environ = &env;
                    defer twin.environ = null;
                    try twin.exec(io, &.{ "rebase", "-q", "-i", "origin/main~1" });
                },
                .bisect => {
                    try twin.exec(io, &.{ "bisect", "start" });
                    try twin.exec(io, &.{ "checkout", "-q", "--detach" });
                },
            }
        }
        twins.by_git.report_failures = false;
        try expect.failure(error.GitFailed, twins.by_git.exec(io, &.{ "fetch", "origin", "+main:topic" }));
        twins.by_git.report_failures = true;
        {
            var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
            defer repo.deinit(io);
            try expect.failure(error.WouldUpdateCheckedOutBranch, fetch(gpa, io, &repo, "origin", to_topic));
        }
        for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.exec(io, if (held == .rebase) &.{ "rebase", "--abort" } else &.{ "bisect", "reset" });
    }
}

test "a checked-out branch with no commit yet is not fetched into" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 2);
    defer twins.deinit(gpa);
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
    twins.by_git.report_failures = false;
    try expect.failure(error.GitFailed, twins.by_git.exec(io, &.{ "fetch", "origin", "main:main" }));
    {
        var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
        defer repo.deinit(io);
        try expect.failure(error.WouldUpdateCheckedOutBranch, fetch(gpa, io, &repo, "origin", .{
            .means = .none,
            .hooks = null,
            .who = test_who,
            .refspecs = &.{"main:main"},
        }));
    }
    try expectSameRefs(gpa, io, &twins.by_git, &twins.by_relic);

    // Asked for, as `git pull` asks, it is made.
    var made = try twins.fetchBoth(gpa, io, &.{ "--update-head-ok", "origin", "main:main" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"main:main"},
        .update_head_ok = true,
        .reflog_action = "fetch --update-head-ok origin main:main",
    });
    defer made.deinit();
    const main = try twins.by_relic.line(io, &.{ "rev-parse", "--verify", "refs/heads/main" });
    gpa.free(main);
}

test "fetch.fsckObjects and fetch.fsck.* refuse and allow what they do for git fetch" {
    const gpa = testing.allocator;
    const io = testing.io;
    // git fetch sets refs/remotes/<remote>/HEAD, when it is missing, from 2.48 on.
    var twins = try Twins.init(gpa, io, 2);
    defer twins.deinit(gpa);
    // A url git's fsck refuses, which an older git would have handed to
    // a submodule clone as an option.
    try twins.source.writeFile(io, ".gitmodules", "[submodule \"a\"]\n\tpath = a\n\turl = -u/x\n");
    try twins.source.exec(io, &.{ "add", ".gitmodules" });
    try twins.source.exec(io, &.{ "commit", "-q", "-m", "modules" });
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.setConfig(io, "fetch.fsckObjects", "true");

    twins.by_git.report_failures = false;
    try expect.failure(error.GitFailed, twins.by_git.exec(io, &.{ "fetch", "origin" }));
    {
        var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
        defer repo.deinit(io);
        try expect.failure(error.MalformedBlob, fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who }));
    }

    // Lowered to a warning, it comes in for both, and is said.
    for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.setConfig(io, "fetch.fsck.gitmodulesUrl", "warn");
    // (`git fsck` reads `fsck.*`, not `fetch.fsck.*`, so the twins are
    // compared by their refs alone.)
    try twins.by_git.exec(io, &.{ "fetch", "origin" });
    var warnings: warning.Warnings = .init(gpa);
    defer warnings.deinit();
    {
        var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
        defer repo.deinit(io);
        var outcome = try fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .warnings = &warnings });
        outcome.deinit();
    }
    try expectSameRefs(gpa, io, &twins.by_git, &twins.by_relic);
    var said = false;
    for (warnings.items.items) |w| switch (w) {
        .fsck => |f| said = said or std.mem.startsWith(u8, f.message, "gitmodulesUrl: disallowed submodule url: -u/x"),
        else => {},
    };
    try testing.expect(said);
}

test "a fetch that fails after it wrote the shallow boundary leaves the open repository holding what the file holds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const source_path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(source_path);
    const url = try gpa.print("file://{s}", .{source_path});
    defer gpa.free(url);
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    try here.addRemote(io, "origin", url);
    try here.exec(io, &.{ "fetch", "-q", "--depth=1", "origin", "refs/heads/main:refs/remotes/origin/main" });
    try testremote.addCommits(gpa, io, &source, 3, 1);

    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    // The last thing a fetch writes, in the way.
    try here.dir.deleteFile(io, ".git/FETCH_HEAD");
    try here.dir.createDirPath(io, ".git/FETCH_HEAD");
    if (fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .depth = 1 })) |made| {
        var outcome = made;
        outcome.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}

    const written = try here.readFile(io, ".git/shallow");
    defer gpa.free(written);
    try expect.equal(std.mem.count(u8, written, "\n"), @as(usize, repo.objectDatabase().shallow.count()));
    var lines = std.mem.tokenizeScalar(u8, written, '\n');
    while (lines.next()) |line| try testing.expect(repo.objectDatabase().shallow.contains(try Oid.parse(.sha1, line)));
    // The boundary the ref written stands on is among them.
    const at = (try repo.refStore().resolve(gpa, io, "refs/remotes/origin/main")).?;
    defer gpa.free(at.name);
    try testing.expect(repo.objectDatabase().shallow.contains(at.oid));
    try here.exec(io, &.{ "fsck", "--strict", "--no-dangling" });
}

test "a ref that cannot be written is the only one a fetch leaves, with a hook to tell and without, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    for ([_]bool{ false, true }) |hooked| {
        var twins = try Twins.init(gpa, io, 2);
        defer twins.deinit(gpa);
        for ([_][]const u8{ "held", "topic", "zeta" }) |name| try twins.source.exec(io, &.{ "branch", name });
        var first = try twins.fetchBoth(gpa, io, &.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
        first.deinit();
        // `topic` gives way to a branch below it, which the one kept here
        // stands in the way of; `held` is another writer's just now.
        try twins.source.exec(io, &.{ "branch", "-q", "-D", "topic" });
        try testremote.addCommits(gpa, io, &twins.source, 2, 1);
        for ([_][]const u8{ "held", "topic/a", "zeta" }) |name| try twins.source.exec(io, &.{ "branch", "-f", name });
        for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.writeFile(io, ".git/refs/remotes/origin/held.lock", "");

        twins.by_git.report_failures = false;
        try expect.failure(error.GitFailed, twins.by_git.exec(io, &.{ "fetch", "origin" }));
        var repo = try Repository.open(gpa, io, twins.by_relic.dir, .{});
        defer repo.deinit(io);
        var runner = try hooks_mod.Runner.init(gpa, io, .{
            .config = repo.configuration(),
            .git_dir = .of(repo.gitDirectory()),
            .common_dir = .of(repo.commonDirectory()),
            .work_dir = null,
        }, .{ .environ = &env }, .{ .output = .capture });
        defer runner.deinit();
        var outcome = try fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = if (hooked) &runner else null, .who = test_who });
        defer outcome.deinit();
        try testing.expect(outcome.anyRejected());
        for (outcome.updates) |u| {
            const refused = std.mem.eql(u8, u.remote_ref, "refs/heads/held") or std.mem.eql(u8, u.remote_ref, "refs/heads/topic/a");
            try expect.equal(refused, u.result == .not_written);
        }
        for ([_]*testgit.Repo{ &twins.by_git, &twins.by_relic }) |twin| try twin.dir.deleteFile(io, ".git/refs/remotes/origin/held.lock");
        try expectSameRefs(gpa, io, &twins.by_git, &twins.by_relic);
        const theirs = try twins.by_git.readFile(io, ".git/FETCH_HEAD");
        defer gpa.free(theirs);
        const ours = try twins.by_relic.readFile(io, ".git/FETCH_HEAD");
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
    }
}

test "a prune leaves the refs a negative refspec excludes, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try Twins.init(gpa, io, 2);
    defer twins.deinit(gpa);
    for ([_][]const u8{ "a", "b", "c" }) |name| try twins.source.exec(io, &.{ "branch", name });
    var first = try twins.fetchBoth(gpa, io, &.{ "origin", "refs/heads/*:refs/heads/kept/*" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"refs/heads/*:refs/heads/kept/*"} });
    first.deinit();
    try twins.source.exec(io, &.{ "branch", "-q", "-D", "a", "b" });
    const specs = [_][]const u8{ "refs/heads/*:refs/heads/kept/*", "^refs/heads/b" };
    var pruned = try twins.fetchBoth(gpa, io, &.{ "--prune", "origin", specs[0], specs[1] }, .{ .means = .none, .hooks = null, .who = test_who, .prune = true, .refspecs = &specs });
    defer pruned.deinit();
    try expect.equal(@as(usize, 1), pruned.pruned.len);
    try testing.expectEqualStrings("refs/heads/kept/a", pruned.pruned[0]);
}

test "unshallowing a whole repository and a filtered fetch are refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    try expect.failure(error.NotShallow, fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .unshallow = true }));
    try expect.failure(error.NotAPromisorRemote, fetch(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .filter = "blob:none" }));
}

test "a linked reftable fetch sees the main worktree branch through its backend" {
    const gpa = testing.allocator;
    const io = testing.io;
    var main = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer main.deinit();
    try main.exec(io, &.{ "commit", "--allow-empty", "-qm", "base" });
    var linked = testing.tmpDir(.{ .iterate = true });
    defer linked.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try linked.dir.realPath(io, &path_buf)];
    try main.exec(io, &.{ "worktree", "add", "-qb", "linked", path });
    var repo = try Repository.open(gpa, io, linked.dir, .{});
    defer repo.deinit(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try expect.failure(error.WouldUpdateCheckedOutBranch, refuseCheckedOut(arena.allocator(), io, &repo, &.{.{ .name = "refs/heads/main", .oid = .zero(.sha1), .dst = "refs/heads/main", .force = false, .status = .merge }}));
}

/// `maintenance`'s prefetch task (`maintenance_task_prefetch`): each
/// configured remote but those with `remote.<name>.skipDefaultUpdate`
/// fetched as `git fetch <remote> --prefetch --prune --no-tags
/// --no-write-fetch-head --recurse-submodules=no`, `template` giving the
/// rest. The first failure is returned once every remote is tried, as
/// git's loop runs on; a cancel at once.
pub fn prefetchAll(gpa: Allocator, io: Io, repo: *Repository, template: Options) Self.Error!void {
    const names = try remote_mod.names(gpa, repo.configuration());
    defer gpa.free(names);
    var first: ?Self.Error = null;
    for (names) |name| {
        var remote = try remote_mod.Remote.get(gpa, repo.configuration(), repo.objectFormat(), name);
        defer remote.deinit();
        if (remote.skip_default_update) continue;
        var options = template;
        options.refspecs = &.{};
        options.prefetch = true;
        options.prune = true;
        options.tags = .none;
        options.write_fetch_head = false;
        options.recurse_submodules = .off;
        var outcome = fetch(gpa, io, repo, name, options) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (first == null) first = err;
            continue;
        };
        outcome.deinit();
    }
    if (first) |err| return err;
}

/// `prefetchAll` as `maintenance.run` asks for it: `maintenance()` is the
/// `maintenance.Prefetch` to hand it; a failure is kept in `failure`, a
/// cancel returned.
pub const Prefetcher = struct {
    gpa: Allocator,
    options: Options,
    failure: ?Self.Error = null,
    interface: maintenance_mod.Prefetch = .{ .vtable = &.{ .fetch = run } },

    pub fn maintenance(p: *Prefetcher) *maintenance_mod.Prefetch {
        return &p.interface;
    }

    fn run(prefetch: *maintenance_mod.Prefetch, io: Io, repo: *Repository) maintenance_mod.Prefetch.Error!void {
        const p: *Prefetcher = @alignCast(@fieldParentPtr("interface", prefetch)); // this function is installed only on a Prefetcher's interface
        prefetchAll(p.gpa, io, repo, p.options) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            p.failure = err;
            return error.PrefetchFailed;
        };
    }
};

test "a peel that fails to read returns the failure, at every call of a fetch" {
    try testremote.everyPeelFails(testing.allocator, testing.io, commitOf);
    try testremote.everyPeelFails(testing.allocator, testing.io, isCommitish);
}
