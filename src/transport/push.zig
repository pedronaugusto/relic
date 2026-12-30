//! `git push`: update a remote's refs from this repository's, with the
//! objects they need.
//!
//! Which refs go where comes from the refspecs the caller names, else the
//! remote's `push` refspecs, else `push.default`: `simple` — the current
//! branch to the branch of the same name, which must be its upstream when
//! pushing to its own remote — `current`, `upstream`, `matching` or
//! `nothing`. A source is a ref this repository has, named in full or as
//! git abbreviates it, or an object name; a destination not named in full
//! is found among the remote's refs or guessed from the source, as git
//! guesses it.
//!
//! Each update is then judged the way git's `set_ref_status_for_push`
//! judges it, before anything is sent: a ref already at the value is up to
//! date; a tag that exists is not moved; a remote value this repository
//! does not have is "fetch first"; one the new value does not descend from
//! is a non-fast-forward; `+` or `force` overrides all of these; and a
//! lease — `--force-with-lease` — refuses an update whose remote value is
//! no longer the one expected, and forces one whose value is. What is left
//! goes to the `pre-push` hook, when the caller has one to run, and then
//! over the wire with every object the remote lacks. After the remote's
//! report, the remote-tracking refs of what was pushed are moved, logged
//! as git logs them, `update by push`.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const input = @import("input.zig");
const gitdate = @import("../text.zig").date;
const httpsettings_mod = @import("../wire.zig").http_settings;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = aegis.assert;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("../repo/repo.zig");
const rev_walk = @import("../walk/walk.zig");
const refspec_mod = @import("../wire.zig").refspec;
const ref_names = @import("../names.zig").ref;
const remote_mod = @import("../wire.zig").remote;
const branch_mod = @import("../commit/branch.zig");
const Means = @import("transport.zig").Means;
const hooks = @import("../hooks.zig");
const protocol = @import("../wire.zig").protocol;
const transport = @import("transport.zig");
const send_pack = @import("../wire.zig").send_pack;
const odb_mod = @import("../odb/odb.zig");
const object_walk = @import("../walk/object/walk.zig");
const credential = @import("../wire.zig").credential;
const auth = @import("../wire.zig").auth;
const connection = @import("../wire.zig").connection;
const warning = @import("../report.zig").warning;
const config_mod = @import("../config/config.zig");
const signing = @import("../object/signing.zig");
const url_mod = @import("../wire.zig").url;
const progress_mod = @import("../report.zig").progress;

const builtin = @import("builtin");

const Oid = hash.Oid;
const Refspec = refspec_mod.Refspec;
const Repository = repo_mod.Repository;

/// Errors from a push.
pub const Error = error{
    /// A refspec the caller named that git would refuse.
    InvalidRefspec,
    /// A source that names nothing here: git's "src refspec does not match
    /// any".
    SourceNotFound,
    /// A source or destination that names more than one ref.
    AmbiguousRefspec,
    /// An object name pushed with no destination, or a destination that is
    /// not a full ref name and cannot be guessed.
    DestinationNotFullRefname,
    /// A deletion of a ref the remote does not have.
    RemoteRefNotFound,
    /// Two updates of one remote ref.
    ConflictingRefspecs,
    /// `push.default` is `nothing`, or asks for a branch and `HEAD` is not
    /// on one.
    NoPushDestination,
    /// `push.default` asks for the current branch's upstream, and it has
    /// none: git's "The current branch has no upstream branch".
    NoUpstreamBranch,
    /// `push.default=simple`, to the branch's own remote, and its upstream
    /// has another name: git's "The upstream branch of your current branch
    /// does not match the name of your current branch".
    UpstreamNameDiffers,
    /// The current branch has more than one upstream branch.
    MultipleUpstreams,
    /// `push.default=upstream` to a remote that is not the branch's own.
    NotUpstreamRemote,
    /// The `pre-push` hook refused the push.
    PrePushRefused,
    /// The push is to be signed and the server takes no push
    /// certificate: git's "the receiving end does not support --signed
    /// push".
    SignedPushUnsupported,
    /// The server asked for a certificate over a nonce git refuses to
    /// sign: longer than 255 bytes, or holding other than letters, digits
    /// and `-._/+=`.
    InvalidPushCertNonce,
    /// `push.gpgSign` is neither a boolean nor `if-asked`.
    InvalidPushGpgSign,
    /// `push.recurseSubmodules` is not `check`, `on-demand`, `only` or a
    /// false boolean: git's "bad push.recursesubmodules argument".
    InvalidPushRecurse,
    /// Submodules hold commits the push records that no remote of theirs
    /// has: git's "The following submodule paths contain changes that can
    /// not be found on any remote" and "Aborting.". Each is a warning.
    UnpushedSubmodules,
    /// A submodule's push failed: git's "failed to push all needed
    /// submodules". Each is a warning.
    SubmodulePushFailed,
    /// The remote is not configured in a submodule that needs pushing:
    /// git's "remote '<name>' not configured".
    SubmoduleRemoteNotConfigured,
    /// A refspec's `HEAD` names, in a submodule, a branch other than the
    /// superproject's, or none: git's "HEAD does not match the named
    /// branch in the superproject".
    SubmoduleHeadMismatch,
    /// A refspec's source names no single ref in a submodule: git's "src
    /// refspec '<src>' must name a ref".
    SubmoduleRefspecUnmatched,
    /// `atomic` across several remotes: git's "--atomic can only be used
    /// when pushing to one remote".
    AtomicAcrossRemotes,
} || hooks.InitError || sub_changes.Error || signing.Error || config_mod.ValueError || BeforeSendError || transport.Error || remote_mod.Error || remote_mod.PushDefaultError || refs_mod.TransactionError || object_walk.Error || rev_walk.Error || branch_mod.Error || refs_mod.Store.ReadLogError;

/// What a `pre-push` hook is shown: one line of its input.
pub const PrePushUpdate = struct {
    /// The local ref, or `(delete)` for a deletion.
    local_ref: []const u8,
    /// Its value, zero for a deletion.
    local_oid: Oid,
    remote_ref: []const u8,
    /// The remote's value, zero where it has none.
    remote_oid: Oid,
};

/// The program's own check of a push, made where git runs `pre-push` and
/// before the repository's hook of that name (`Options.hooks`): a node its
/// owner embeds, found again from the node by `@fieldParentPtr`.
pub const PrePush = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// Called with the remote's name — its URL when it has none — the
        /// URL, and every update about to be sent. Returning false stops
        /// the push before anything is sent.
        run: *const fn (hook: *PrePush, remote: []const u8, url: []const u8, updates: []const PrePushUpdate) bool,
    };

    pub fn run(hook: *PrePush, remote: []const u8, url: []const u8, updates: []const PrePushUpdate) bool {
        return hook.vtable.run(hook, remote, url, updates);
    }
};

/// `--force-with-lease=<ref>[:<expect>]`.
pub const Lease = struct {
    /// The remote ref, named in full.
    ref: []const u8,
    /// The value it must have. `null` takes the remote-tracking ref's value,
    /// which is what the bare `--force-with-lease` means; a remote-tracking
    /// ref that does not exist expects the ref not to exist.
    expect: ?Oid = null,
};

pub const BeforeSendError = Allocator.Error || Io.Cancelable || error{BeforeSendFailed};
/// Content preparation before any ref is sent: a node its owner embeds,
/// found again from the node by `@fieldParentPtr`.
pub const BeforeSend = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        run: *const fn (prepare: *BeforeSend, gpa: Allocator, io: Io, repo: *Repository, before: BeforeSendInput) BeforeSendError!void,
    };

    pub fn run(prepare: *BeforeSend, gpa: Allocator, io: Io, repo: *Repository, before: BeforeSendInput) BeforeSendError!void {
        return prepare.vtable.run(prepare, gpa, io, repo, before);
    }
};
pub const BeforeSendInput = struct {
    remote: []const u8,
    refs: []const []const u8,
    /// What is about to be sent, each with the path it was found at.
    objects: []const odb_mod.PackEntry,
};

/// A branch set to track the branch it was pushed to.
pub const Tracked = struct {
    branch: []const u8,
    upstream: branch_mod.Upstream,
};

/// How a push runs.
pub const Options = struct {
    /// Refspecs, as on git's command line. Empty takes the remote's `push`
    /// refspecs, then `push.default`.
    refspecs: []const []const u8 = &.{},
    /// Update even where the new value does not descend from the old one.
    force: bool = false,
    leases: []const Lease = &.{},
    /// Update every ref or none.
    atomic: bool = false,
    /// `--push-option` values for the remote's hooks; `null` takes
    /// `push.pushOption`, an empty value clearing those before it.
    push_options: ?[]const []const u8 = null,
    /// `--follow-tags`: the annotated tags the remote lacks, on commits it
    /// will have, pushed too; `null` takes `push.followTags`.
    follow_tags: ?bool = null,
    /// `--force-if-includes`: a lease that expects the remote-tracking
    /// ref's value also asks that the remote's value be in the local ref's
    /// log, or reachable from what it names; `null` takes
    /// `push.useForceIfIncludes`. Without a lease it does nothing.
    force_if_includes: ?bool = null,
    /// `--set-upstream`: each branch pushed to a branch tracks it after.
    /// `push.autoSetupRemote` sets it for a default push of a branch with
    /// no upstream.
    set_upstream: bool = false,
    /// Work everything out and send nothing.
    dry_run: bool = false,
    /// `--recurse-submodules`: whether the submodules' commits the push
    /// records must be on a remote of theirs (`check`), are pushed first
    /// (`on_demand`), or are pushed alone (`only`), as git's
    /// `transport_push` has it. `null` takes `push.recurseSubmodules` or
    /// `submodule.recurse` (`on_demand` when true), the later set.
    recurse_submodules: ?Recurse = null,
    /// git's `--recurse-submodules=only-is-on-demand`, what a
    /// superproject's push asks of a submodule's: `only` from the
    /// configuration is taken as `on_demand`, with git's warning, since
    /// the superproject needs the submodule's own refs pushed too.
    in_superproject: bool = false,
    /// Sign the push with a certificate the server keeps: `--signed`.
    /// `null` takes `push.gpgSign`. Signing runs `signing`'s programs,
    /// which needs `means.programs`.
    signed: ?send_pack.PushCert = null,
    /// Who the remote-tracking refs' log entries are written as, and when.
    who: object.Signature,
    /// The hooks to run, or `null` for none: `pre-push`, which may refuse
    /// the push before anything is sent, and `reference-transaction`, told
    /// of each remote-tracking ref in a transaction of its own, as
    /// `git push` runs them. A submodule pushed first runs its own, with
    /// the same permission and options.
    hooks: ?*hooks.Runner,
    /// A check of the program's own, before the `pre-push` hook.
    pre_push: ?*PrePush = null,
    /// Content preparation by an operation owner, before any ref is sent.
    before_send: ?*BeforeSend = null,
    /// What the remote is reached with: the permission to run programs,
    /// which an ssh remote and a credential helper need, and the network,
    /// which an `http(s)` or `git://` remote needs (`transport.Means`).
    means: Means,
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
    /// The filters of a repository on this machine whose checked-out branch
    /// the push moves: `receive_pack.Options.filters`, whose default is that
    /// repository's own drivers.
    receive_filters: submodule.FilterSource = .configured,
    /// Whether the person named this remote themselves:
    /// `transport.Options.from_user`.
    /// A submodule's clone and fetch pass false, so a `.gitmodules` cannot
    /// reach a repository on this machine unless `protocol.file.allow` says
    /// it may.
    from_user: ?bool = null,
};

/// git's `--recurse-submodules` values for a push.
pub const Recurse = enum { no, check, on_demand, only };

/// What happened to one ref.
pub const RefResult = struct {
    /// The push URL this result is for.
    url: []const u8,
    /// The local ref pushed, or `null` for a deletion or an object name.
    local_ref: ?[]const u8,
    remote_ref: []const u8,
    /// The remote's value before, zero where it had none.
    old: Oid,
    /// The value pushed, zero for a deletion.
    new: Oid,
    status: Status, // a ref's report, as git's push_refs sets it: each value an outcome
    /// Whether an update that would otherwise be refused was forced.
    forced: bool = false,
    /// What the ref's lease expected the remote to hold, zero for no ref,
    /// or `null` where no lease is on it.
    expected: ?Oid = null,
    /// The remote's reason, for `rejected_by_remote`, or what it added to
    /// an update it took.
    message: ?[]const u8 = null,
    /// What the remote said each update it took became, when it said more
    /// than the ref: a `proc-receive` hook's or a remote helper's `option`
    /// lines, each a line of its own in git's report.
    updates: []const send_pack.RefReport.Update = &.{},
    /// Why the remote-tracking ref could not follow, when the remote took
    /// the update and it did not: a ref in its way, or its lock held. The
    /// push itself is done, as git's is, which prints the error and goes on.
    tracking_failed: ?Error = null,
    /// Why the branch pushed could not be set to track the ref, when
    /// `Options.set_upstream` asked for it: the configuration file's lock
    /// held, say. The push itself is done, as git's is.
    upstream_failed: ?Error = null,

    /// What became of the update.
    pub const Status = enum {
        /// Updated.
        ok,
        /// Already at that value.
        up_to_date,
        /// Not sent: the new value does not descend from the old.
        rejected_non_fast_forward,
        /// Not sent: the remote's value is not here, so whether this
        /// descends from it is unknown.
        rejected_fetch_first,
        /// Not sent: a tag that already exists on the remote.
        rejected_already_exists,
        /// Not sent: the old or the new value is not a commit.
        rejected_needs_force,
        /// Not sent: the remote's value is not what the lease expected.
        rejected_stale,
        /// Sent and refused by the remote; `message` says why.
        rejected_by_remote,
        /// Not sent: the remote's ref moved since it was last fetched, and
        /// the push asked for it to include what it holds (a remote
        /// helper's `remote ref updated since checkout`).
        rejected_remote_updated,
        /// Sent, and the remote did not say what became of it: git's
        /// "remote failed to report status".
        unreported,
        /// A remote helper had nothing to match it to: git's `[no match]`,
        /// which is no failure.
        no_match,
        /// Not applied: the push was atomic and another ref was refused.
        atomic_failed,
        /// Worked out and not sent, for a dry run.
        not_sent,
    };

    /// Whether this ref was refused.
    pub fn rejected(r: RefResult) bool {
        return switch (r.status) {
            .ok, .up_to_date, .not_sent, .no_match => false,
            else => true,
        };
    }
};

/// What a push did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    refs: []const RefResult,
    /// The branches `set_upstream` set to track what they were pushed to.
    upstreams: []const Tracked = &.{},
    /// Whether the remote took the pack.
    unpack_ok: bool = true,
    /// Why it did not.
    unpack_message: ?[]const u8 = null,
    /// A remote's report had an `option` line with no `ok` before it, which
    /// git reports and fails the push for, keeping what the rest said
    /// (`send_pack.Report.stray_option`).
    stray_option: bool = false,

    /// Release everything.
    pub fn deinit(outcome: *Outcome) void {
        outcome.arena.deinit();
        outcome.* = undefined;
    }

    /// Whether any ref was refused — git's exit status of 1.
    pub fn anyRejected(outcome: *const Outcome) bool {
        if (!outcome.unpack_ok or outcome.stray_option) return true;
        for (outcome.refs) |r| {
            if (r.rejected()) return true;
        }
        return false;
    }
};

/// An update worked out from a refspec.
const Update = struct {
    local_ref: ?[]const u8,
    new: Oid,
    remote_ref: []const u8,
    force: bool,
    /// The source as the refspec writes it, where it names no ref under
    /// `refs/`: what `pre-push` reads for it.
    source: ?[]const u8 = null,
};

/// Push from `repo` to `remote_name`, a configured remote or a URL. A
/// remote with several push URLs is pushed to each in turn, as git pushes
/// to each, and every URL's results are in the outcome.
pub fn push(gpa: Allocator, io: Io, repo: *Repository, remote_name: []const u8, options: Options) Self.Error!Outcome {
    var outcome: Outcome = .{ .arena = .init(gpa), .refs = &.{} };
    errdefer outcome.arena.deinit();
    const arena = outcome.arena.allocator();

    var remote = try remote_mod.Remote.get(gpa, repo.configuration(), repo.objectFormat(), remote_name);
    defer remote.deinit();

    var specs: std.ArrayList(Refspec) = .empty;
    for (options.refspecs) |text| {
        try specs.append(arena, Refspec.parse(try arena.dupe(u8, text), .push, repo.objectFormat()) catch return error.InvalidRefspec);
    }
    if (specs.items.len == 0) {
        for (remote.push) |spec| try specs.append(arena, spec);
    }
    var settled = options;
    if (specs.items.len == 0) {
        if (try defaultRefspecs(arena, gpa, io, repo, &remote, remote_name, &specs)) settled.set_upstream = true;
    }
    // Read before anything is sent, not once the remote has moved.
    if (settled.set_upstream) _ = try branch_mod.configuredRebase(repo.configuration());
    settled.push_options = options.push_options orelse try remote_mod.resetList(arena, repo.configuration(), "push.pushoption");
    settled.follow_tags = options.follow_tags orelse try repo.configuration().getBool("push.followtags", false);
    settled.force_if_includes = options.force_if_includes orelse try repo.configuration().getBool("push.useforceifincludes", false);
    settled.recurse_submodules = try recursion(repo.configuration(), options);

    var results: std.ArrayList(RefResult) = .empty;
    for (remote.push_urls) |url| {
        try pushTo(arena, gpa, io, repo, &remote, try arena.dupe(u8, url), specs.items, settled, &results, &outcome);
    }
    outcome.refs = try results.toOwnedSlice(arena);
    return outcome;
}

/// git 2.55's remotes for `git push <name>`: those `remotes.<name>`
/// lists, split at blanks, in order and as often as listed; else the
/// name itself, a remote or a URL. `arena`'s.
pub fn remotesToPush(arena: Allocator, config: *const config_mod.Config, name: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = config.iterate(&.{try arena.print("remotes.{s}", .{name})});
    while (it.next()) |entry| {
        var words = std.mem.tokenizeAny(u8, entry.value orelse "", " \t\n");
        while (words.next()) |word| try out.append(arena, word);
    }
    if (out.items.len == 0) try out.append(arena, name);
    return out.items;
}

/// One remote's part of `pushMany`: what came of it, or why not.
pub const Pushed = union(enum) {
    pushed: Outcome,
    failed: Self.Error,
};

/// What `pushMany` did, remote by remote, in the order given.
pub const Many = struct {
    pub const Error = Self.Error;

    names: []const []const u8,
    results: []Pushed,
    gpa: Allocator,

    pub fn deinit(m: *Many) void {
        for (m.results) |*r| switch (r.*) {
            .pushed => |*outcome| outcome.deinit(),
            .failed => {},
        };
        m.gpa.free(m.results);
        m.* = undefined;
    }

    /// Whether a remote's push failed or refused a ref: git's "could not
    /// push to <name>" and its exit status.
    pub fn anyFailed(m: *const Many) bool {
        for (m.results) |r| switch (r) {
            .pushed => |outcome| if (outcome.anyRejected()) return true,
            .failed => return true,
        };
        return false;
    }
};

/// git 2.55's `push_multiple`: each of `names` pushed in turn as `push`
/// pushes it, a failure noted and the rest still pushed; `atomic` across
/// more than one is `error.AtomicAcrossRemotes`.
pub fn pushMany(gpa: Allocator, io: Io, repo: *Repository, names: []const []const u8, options: Options) Self.Error!Many {
    if (options.atomic and names.len > 1) return error.AtomicAcrossRemotes;
    const results = try gpa.alloc(Pushed, names.len);
    errdefer gpa.free(results);
    for (names, 0..) |name, i| {
        results[i] = if (push(gpa, io, repo, name, options)) |outcome| .{ .pushed = outcome } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| {
                for (results[0..i]) |*done| switch (done.*) {
                    .pushed => |*o| o.deinit(),
                    .failed => {},
                };
                return e;
            },
            else => .{ .failed = err },
        };
    }
    return .{ .names = names, .results = results, .gpa = gpa };
}

/// One push URL's part of a push.
fn pushTo(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    url: []const u8,
    specs: []const Refspec,
    options: Options,
    all_results: *std.ArrayList(RefResult),
    outcome: *Outcome,
) Error!void {
    var session = try openSession(gpa, io, repo, remote, url, options);
    defer session.deinit(io);
    var remote_refs = try session.listRefs(gpa, io, &.{});
    defer remote_refs.deinit();

    var local_refs = try repo.refStore().list(gpa, io, "refs/");
    defer local_refs.deinit();

    const theirs = try byName(arena, remote_refs.refs);
    const updates = try matchRefs(arena, gpa, io, repo, &local_refs, .{ .listed = remote_refs.refs, .by_name = &theirs }, specs, options.follow_tags.?);

    // Judge each before anything is sent.
    const results = try judgeAll(arena, gpa, io, repo, remote, url, updates, &theirs, options);
    assert.invariant(results.len == updates.len, "judgeAll gives one result per update");

    var commands: std.ArrayList(send_pack.Command) = .empty;
    // What a remote helper is told beside: the local ref, the `+` and what
    // a lease expects.
    var sources: std.ArrayList(?[]const u8) = .empty;
    var forced: std.ArrayList(bool) = .empty;
    var expected: std.ArrayList(?Oid) = .empty;
    const order = try sendOrder(arena, results, &remote_refs);
    assert.invariant(order.len == results.len, "matchRefs refuses two updates of one ref");
    for (order) |i| {
        const r = results[i];
        const u = updates[i];
        if (r.status != .ok) continue;
        try commands.append(arena, .{ .name = r.remote_ref, .old = r.old, .new = r.new });
        try sources.append(arena, r.local_ref);
        try forced.append(arena, u.force or options.force);
        try expected.append(arena, r.expected);
    }

    if (options.pre_push) |hook| try runPrePush(arena, hook, remote.name orelse url, url, results);
    if (options.hooks) |runner| try runPrePushHook(arena, io, runner, .{ .remote = remote.name orelse url, .url = url, .order = order, .updates = updates, .results = results });
    const recurse = options.recurse_submodules.?;
    if (recurse != .no and repo.workDirectory() != null) try checkSubmodules(arena, gpa, io, repo, .{ .remote = remote.name orelse url, .specs = specs, .results = results }, options);
    // `only` sends nothing of its own, and moves no remote-tracking ref.
    if (recurse == .only) {
        for (results) |*r| if (r.status == .ok) {
            r.status = .not_sent;
        };
        if (options.set_upstream and !options.dry_run) try setUpstreams(arena, gpa, io, repo, remote.name orelse url, .{ .results = results, .order = order }, outcome);
        try all_results.appendSlice(arena, results);
        return;
    }

    // Whether the server takes a signed push is asked before anything is
    // sent, a dry run's included, as git's send-pack asks it.
    var certificate_nonce: ?[]const u8 = null;
    var helper_cert: send_pack.PushCert = .never;
    const signed = options.signed orelse try pushCertSetting(repo.configuration());
    if (signed != .never) switch (session.certOffer()) {
        .helper => helper_cert = signed,
        .nonce => |offered| if (offered) |nonce| {
            if (!validNonce(nonce)) return error.InvalidPushCertNonce;
            certificate_nonce = nonce;
        } else switch (signed) {
            .always => return error.SignedPushUnsupported,
            .if_asked => if (options.warnings) |sink| try sink.add(.push_cert_not_asked),
            .never => unreachable,
        },
    };

    if (options.dry_run) {
        for (results) |*r| {
            if (r.status == .ok) r.status = .not_sent;
        }
        try all_results.appendSlice(arena, results);
        return;
    }

    if (commands.items.len != 0) {
        const certificate = if (certificate_nonce) |nonce|
            try pushCertificate(arena, gpa, io, repo, url, nonce, commands.items, options)
        else
            null;
        const commons = if (try repo.configuration().getBool("push.negotiate", false)) try negotiatedCommons(arena, gpa, io, repo, remote, url, commands.items, options) else &.{};
        try send(arena, gpa, io, repo, &session, remote.name orelse url, remote_refs.refs, commons, .{
            .commands = commands.items,
            .objects = &.{},
            .atomic = options.atomic,
            .push_options = options.push_options.?,
            .who = options.who,
            .progress = options.progress,
            .sources = sources.items,
            .force = forced.items,
            .expected = expected.items,
            .certificate = certificate,
            .push_cert = helper_cert,
        }, options, results, outcome);
    }

    // What the remote took moves its remote-tracking ref, in the order and
    // as git moves it: for a remote given as a URL, the configured remote
    // pushing there.
    var for_tracking = try remote.forPushTracking(gpa, repo.configuration(), repo.objectFormat());
    defer if (for_tracking) |*t| t.deinit();
    const tracking_remote = if (for_tracking) |*t| t else remote;
    for (order) |i| {
        const r = &results[i];
        if (r.status != .ok and r.status != .up_to_date) continue;
        try updateTracking(gpa, io, repo, tracking_remote, r, options);
    }
    if (options.set_upstream) try setUpstreams(arena, gpa, io, repo, remote.name orelse url, .{ .results = results, .order = order }, outcome);
    try all_results.appendSlice(arena, results);
}

/// `recurse_submodules`, else the later of `push.recurseSubmodules` and
/// `submodule.recurse`; `only` in a submodule's push taken as `on_demand`.
fn recursion(config: *const config_mod.Config, options: Options) Error!Recurse {
    var found: Recurse = .no;
    if (options.recurse_submodules) |r| {
        found = r;
    } else {
        var it = config.iterate(&.{ "push.recursesubmodules", "submodule.recurse" });
        while (it.next()) |entry| {
            const text = entry.value orelse "true";
            if (std.ascii.eqlIgnoreCase(entry.section, "submodule")) {
                found = if (config_mod.parseBool(text) catch return error.MalformedValue) .on_demand else .no;
                continue;
            }
            found = if (config_mod.parseBool(text)) |on| (if (on) return error.InvalidPushRecurse else .no) else |_| if (std.mem.eql(u8, text, "on-demand"))
                .on_demand
            else if (std.mem.eql(u8, text, "check"))
                .check
            else if (std.mem.eql(u8, text, "only"))
                .only
            else
                return error.InvalidPushRecurse;
        }
    }
    if (options.in_superproject and found == .only) {
        try warning.note(options.warnings, .push_recurse_only_on_demand);
        found = .on_demand;
    }
    return found;
}

/// What `checkSubmodules` measures the push by.
const Pushing = struct { remote: []const u8, specs: []const Refspec, results: []const RefResult };

/// git's `transport_push` for the submodules: under `on_demand` and
/// `only`, each that needs it pushed first, after git's push-check in it
/// when the remote is configured; then, under `check`, or those two when
/// something is sent, every submodule's recorded commits on a remote of
/// its own, or `error.UnpushedSubmodules`.
fn checkSubmodules(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, p: Pushing, options: Options) Error!void {
    const recurse = options.recurse_submodules.?;
    var commits: std.ArrayList(Oid) = .empty;
    for (p.results) |r| if (!r.new.isZero()) try commits.append(arena, r.new);
    const range: sub_changes.PushRange = .{ .commits = commits.items, .remote = p.remote };
    if (recurse == .on_demand or recurse == .only) {
        const needs = try sub_changes.unpushedSubmodules(arena, gpa, io, repo, range);
        if (needs.len != 0) try pushSubmodules(arena, gpa, io, repo, needs, p, options);
    }
    if (recurse == .check or !options.dry_run) {
        const left = try sub_changes.unpushedSubmodules(arena, gpa, io, repo, range);
        for (left) |u| try warning.note(options.warnings, .{ .submodule_unpushed = u.path });
        if (left.len != 0) return error.UnpushedSubmodules;
    }
}

/// git's `push_unpushed_submodules`: with a configured remote, the
/// push-check in each first, then each pushed to that remote with the
/// push's refspecs -- else to its own default, as a plain `git push` --
/// with the push's options and `in_superproject`.
fn pushSubmodules(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, needs: []const sub_changes.Unpushed, p: Pushing, options: Options) Error!void {
    const configured = remote_mod.isConfigured(repo.configuration(), p.remote);
    var raw: std.ArrayList([]const u8) = .empty;
    for (p.specs) |spec| try raw.append(arena, try refspecText(arena, spec));
    if (configured) {
        const head = try headName(gpa, io, repo);
        defer gpa.free(head);
        for (needs) |u| {
            var sub = (try submodule.openRepository(gpa, io, repo, .{ .path = u.path, .name = u.name }, null)) orelse continue;
            defer sub.deinit(io);
            try pushCheck(gpa, io, &sub, .{ .head = head, .remote = p.remote, .specs = p.specs });
        }
    }
    var failed = false;
    for (needs) |u| {
        var sub = (try submodule.openRepository(gpa, io, repo, .{ .path = u.path, .name = u.name }, null)) orelse continue;
        defer sub.deinit(io);
        var tracking = try sub.refStore().list(gpa, io, "refs/remotes/");
        const has_remote = tracking.entries.len != 0;
        tracking.deinit();
        if (!has_remote) continue;
        const target = if (configured) p.remote else try defaultPushRemote(arena, gpa, io, &sub);
        var runner = try lent_runner.ownRunner(io, &sub, options.hooks);
        defer if (runner) |*r| r.deinit();
        var pushed = push(gpa, io, &sub, target, .{
            .refspecs = if (configured) raw.items else &.{},
            .push_options = options.push_options,
            .dry_run = options.dry_run,
            .in_superproject = true,
            .who = options.who,
            .hooks = if (runner) |*r| r else null,
            .means = options.means,
            .proxy = options.proxy,
            .prompt = options.prompt,
            .auth_failure = options.auth_failure,
            .warnings = options.warnings,
            .progress = options.progress,
            .receive_filters = options.receive_filters,
            .from_user = options.from_user,
        }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            try lent_runner.takeOutput(&runner, options.hooks);
            try warning.note(options.warnings, .{ .submodule_push_failed = u.path });
            failed = true;
            continue;
        };
        defer pushed.deinit();
        try lent_runner.takeOutput(&runner, options.hooks);
        if (pushed.anyRejected()) {
            try warning.note(options.warnings, .{ .submodule_push_failed = u.path });
            failed = true;
        }
    }
    if (failed) return error.SubmodulePushFailed;
}

/// What `HEAD` names, in full, or `HEAD` itself when it is detached.
fn headName(gpa: Allocator, io: Io, repo: *Repository) Error![]u8 {
    if (try repo.refStore().currentBranch(gpa, io)) |short| {
        defer gpa.free(short);
        return gpa.print("refs/heads/{s}", .{short});
    }
    return gpa.dupe(u8, "HEAD");
}

/// The remote a plain `git push` in `repo` goes to: its branch's push
/// remote, else the fallback.
fn defaultPushRemote(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository) Error![]const u8 {
    const config = repo.configuration();
    const current = (try repo.refStore().currentBranch(gpa, io)) orelse return arena.dupe(u8, remote_mod.fallback(config));
    defer gpa.free(current);
    var branch = try remote_mod.Branch.get(gpa, config, current);
    defer branch.deinit();
    return arena.dupe(u8, branch.pushRemote(config));
}

/// The text a refspec was written as.
fn refspecText(arena: Allocator, spec: Refspec) Allocator.Error![]const u8 {
    if (spec.matching) return if (spec.force) "+:" else ":";
    return arena.print("{s}{s}{s}{s}{s}", .{
        if (spec.force) "+" else "",
        if (spec.negative) "^" else "",
        spec.src,
        if (spec.dst != null) ":" else "",
        spec.dst orelse "",
    });
}

/// What a superproject's push asks a submodule to check.
const PushCheck = struct { head: []const u8, remote: []const u8, specs: []const Refspec };

/// git's `submodule--helper push-check`, in `sub`: the remote configured
/// there, and each refspec's source, but a pattern or `:`, one ref of its
/// own -- or `HEAD` on the branch the superproject's `HEAD` is on.
fn pushCheck(gpa: Allocator, io: Io, sub: *Repository, c: PushCheck) Error!void {
    if (!remote_mod.isConfigured(sub.configuration(), c.remote)) return error.SubmoduleRemoteNotConfigured;
    var refs = try sub.refStore().list(gpa, io, "refs/");
    defer refs.deinit();
    for (c.specs) |spec| {
        if (spec.pattern or spec.matching) continue;
        var matches: Matches = .{};
        for (refs.entries) |ref| matches.add(spec.src, ref.name);
        const count = matches.count();
        if (count == 1) continue;
        if (count == 0 and std.mem.eql(u8, spec.src, "HEAD")) {
            const head = try headName(gpa, io, sub);
            defer gpa.free(head);
            if (!std.mem.eql(u8, head, "HEAD") and std.mem.eql(u8, head, c.head)) continue;
            return error.SubmoduleHeadMismatch;
        }
        return error.SubmoduleRefspecUnmatched;
    }
}

/// git's `get_commons_through_negotiation` (`push.negotiate`): what a
/// fetch's negotiation with `url` finds the remote has of the history
/// being pushed -- from `remote.<name>.negotiationRestrict`, else from each
/// new value, with `negotiationInclude` -- left out of the pack. Useful and
/// not needed: a negotiation that fails leaves nothing out.
fn negotiatedCommons(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, url: []const u8, commands: []const send_pack.Command, options: Options) Error![]const Oid {
    var restrict: std.ArrayList([]const u8) = .empty;
    if (remote.negotiation_restrict.len != 0) {
        try restrict.appendSlice(arena, remote.negotiation_restrict);
    } else for (commands) |c| {
        if (!c.new.isZero()) try restrict.append(arena, try arena.print("{f}", .{c.new}));
    }
    if (restrict.items.len == 0 and remote.negotiation_include.len == 0) return &.{};
    const acked = fetch_mod.negotiateOnly(gpa, io, repo, url, .{
        .hooks = null,
        .who = options.who,
        .means = options.means,
        .proxy = options.proxy,
        .prompt = options.prompt,
        .warnings = options.warnings,
        .from_user = options.from_user,
        .negotiation_restrict = restrict.items,
        .negotiation_include = remote.negotiation_include,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return &.{},
    };
    defer gpa.free(acked);
    return arena.dupe(Oid, acked);
}

/// git's `set_upstreams`: each branch the remote took or had already, to a
/// branch, tracks it -- `HEAD` as the branch it names. They are written in
/// `order`, `sendOrder`'s. One that cannot be written says so in its result
/// (`RefResult.upstream_failed`): the remote has the refs by now, and the
/// other branches and push URLs are still to do.
fn setUpstreams(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, remote_name: []const u8, pushed: struct {
    results: []RefResult,
    order: []const usize,
}, outcome: *Outcome) Error!void {
    var tracked: std.ArrayList(Tracked) = .empty;
    try tracked.appendSlice(arena, outcome.upstreams);
    for (pushed.order) |i| {
        const r = &pushed.results[i];
        if (r.status != .ok and r.status != .up_to_date) continue;
        if (r.new.isZero()) continue;
        var local = r.local_ref orelse continue;
        if (try repo.refStore().read(gpa, io, local)) |value| switch (value) {
            .symbolic => |target| {
                defer gpa.free(target);
                if (std.mem.startsWith(u8, target, "refs/heads/")) local = try arena.dupe(u8, target);
            },
            .direct => {},
        };
        if (!std.mem.startsWith(u8, local, "refs/heads/") or !std.mem.startsWith(u8, r.remote_ref, "refs/heads/")) continue;
        const name = local["refs/heads/".len..];
        const merge = try arena.dupe([]const u8, &.{r.remote_ref});
        const installed = branch_mod.installBranchConfig(arena, io, repo, name, .{ .remote = remote_name, .merge = merge }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => |e| {
                r.upstream_failed = e;
                continue;
            },
        };
        const upstream = installed orelse continue;
        try tracked.append(arena, .{ .branch = name, .upstream = upstream });
    }
    outcome.upstreams = try tracked.toOwnedSlice(arena);
}

/// `push.gpgSign`, every value read as git's callback reads it: a
/// boolean, or `if-asked`.
fn pushCertSetting(config: *const config_mod.Config) Error!send_pack.PushCert {
    var mode: send_pack.PushCert = .never;
    var it = config.iterate(&.{"push.gpgsign"});
    while (it.next()) |entry| {
        const raw = entry.value orelse {
            mode = .always;
            continue;
        };
        if (config_mod.parseBool(raw)) |on| {
            mode = if (on) .always else .never;
        } else |_| {
            if (!std.ascii.eqlIgnoreCase(raw, "if-asked")) return error.InvalidPushGpgSign;
            mode = .if_asked;
        }
    }
    return mode;
}

/// git's `reject_invalid_nonce`: what a server may ask to have signed.
fn validNonce(nonce: []const u8) bool {
    if (nonce.len >= 256) return false;
    for (nonce) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.findScalar(u8, "-./+=_", c) == null) return false;
    }
    return true;
}

/// git's `generate_push_cert`: who pushes, where, the server's nonce and
/// the push options, then the commands, signed as `signing` signs.
fn pushCertificate(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    url: []const u8,
    nonce: []const u8,
    commands: []const send_pack.Command,
    options: Options,
) Error![]const u8 {
    const programs = options.means.programs orelse return error.SigningRequiresPrograms;
    var signer = try signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), programs);
    defer signer.deinit();
    const key_id = try signer.keyId(io, options.who);
    defer gpa.free(key_id);
    var cert: std.ArrayList(u8) = .empty;
    const offset = options.who.offset_minutes;
    const magnitude: u32 = @abs(offset);
    try cert.print(arena, "certificate version 0.1\npusher {s} {d} {c}{d:0>2}{d:0>2}\n", .{
        key_id, options.who.when_secs, @as(u8, if (offset < 0) '-' else '+'), magnitude / 60, magnitude % 60,
    });
    if (url.len != 0) {
        // Over HTTP the URL git's send-pack is handed ends in `/`, which
        // remote-curl adds.
        const scheme = if (url_mod.Url.parse(url)) |parsed| parsed.scheme else |_| .local;
        const slash = (scheme == .http or scheme == .https) and !std.mem.endsWith(u8, url, "/");
        const anonymous = try url_mod.anonymize(gpa, url);
        defer gpa.free(anonymous);
        try cert.print(arena, "pushee {s}{s}\n", .{ anonymous, if (slash) "/" else "" });
    }
    if (nonce.len != 0) try cert.print(arena, "nonce {s}\n", .{nonce});
    for (options.push_options orelse &.{}) |option| try cert.print(arena, "push-option {s}\n", .{option});
    try cert.append(arena, '\n');
    for (commands) |c| try cert.print(arena, "{f} {f} {s}\n", .{ c.old, c.new, c.name });
    const signature = try signer.sign(io, cert.items, null, options.who);
    defer gpa.free(signature);
    try cert.appendSlice(arena, signature);
    return cert.items;
}

/// The session a push to `remote` at `url` talks over.
fn openSession(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, url: []const u8, options: Options) Error!transport.Session {
    const session = try transport.Session.open(gpa, io, url, .{ .service = .receive_pack, .kind = repo.objectFormat() }, .{
        .means = options.means,
        .config = repo.configuration(),
        .remote_name = remote.name,
        .service_program = remote.receive_pack,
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
        .receive_filters = options.receive_filters,
        .from_user = options.from_user,
    });
    return session;
}

/// What becomes of each update before anything is sent, as git judges it;
/// under `--atomic`, one refusal refuses them all.
fn judgeAll(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    url: []const u8,
    updates: []const Update,
    theirs: *const ByName,
    options: Options,
) Error![]RefResult {
    const results = try arena.alloc(RefResult, updates.len);
    var any_refused = false;
    for (updates, results) |u, *result| {
        const old = theirs.get(u.remote_ref) orelse Oid.zero(repo.objectFormat());
        result.* = .{
            .url = url,
            .local_ref = u.local_ref,
            .remote_ref = u.remote_ref,
            .old = old,
            .new = u.new,
            .status = .ok,
        };
        try judge(gpa, io, repo, remote, result, .{ .force = u.force or options.force, .leases = options.leases, .if_includes = options.force_if_includes.? });
        if (result.rejected()) any_refused = true;
    }
    if (options.atomic and any_refused) {
        for (results) |*r| {
            if (r.status == .ok) r.status = .atomic_failed;
        }
    }
    return results;
}

/// Show the pre-push hook point what git's pre-push hook is shown: every
/// update not already refused or up to date. `error.PrePushRefused` when
/// it says no.
/// Whether git's `pre-push` reads a line for `r`: not for a ref it is known
/// will not be pushed.
fn shownToPrePush(r: RefResult) bool {
    return switch (r.status) {
        .rejected_non_fast_forward, .rejected_stale, .rejected_remote_updated, .up_to_date => false,
        else => true,
    };
}

/// git's `run_pre_push_hook`: the repository's own `pre-push`, run with
/// nothing to push too, and for a dry run.
fn runPrePushHook(arena: Allocator, io: Io, runner: *hooks.Runner, pushed: struct {
    remote: []const u8,
    url: []const u8,
    order: []const usize,
    updates: []const Update,
    results: []const RefResult,
}) Error!void {
    var lines: std.ArrayList(hooks.Runner.PushUpdate) = .empty;
    for (pushed.order) |i| {
        const r = pushed.results[i];
        if (!shownToPrePush(r)) continue;
        try lines.append(arena, .{
            .local_ref = if (r.new.isZero()) "(delete)" else pushed.updates[i].source orelse r.local_ref orelse r.remote_ref,
            .local = r.new,
            .remote_ref = r.remote_ref,
            .remote = r.old,
        });
    }
    _ = try runner.prePush(io, pushed.remote, pushed.url, lines.items);
}

fn runPrePush(arena: Allocator, hook: *PrePush, remote_name: []const u8, url: []const u8, results: []const RefResult) Error!void {
    var lines: std.ArrayList(PrePushUpdate) = .empty;
    for (results) |r| {
        if (!shownToPrePush(r)) continue;
        try lines.append(arena, .{
            .local_ref = if (r.new.isZero()) "(delete)" else (r.local_ref orelse r.remote_ref),
            .local_oid = r.new,
            .remote_ref = r.remote_ref,
            .remote_oid = r.old,
        });
    }
    if (lines.items.len != 0 and !hook.run(remote_name, url, lines.items)) {
        return error.PrePushRefused;
    }
}

/// Send `request`'s commands with the objects the remote lacks, LFS
/// objects first, and mark each result with what the remote said.
fn send(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    session: *transport.Session,
    remote_name: []const u8,
    remote_refs: []const protocol.RemoteRef,
    commons: []const Oid,
    request: transport.Session.PushRequest,
    options: Options,
    results: []RefResult,
    outcome: *Outcome,
) Error!void {
    assert.invariant(request.commands.len != 0, "a push with no command sends nothing to a helper");
    // A helper is told each command's source and `+` by position.
    assert.invariant(request.sources.len == request.commands.len, "a source is given with each command");
    assert.invariant(request.force.len == request.commands.len, "a force flag is given with each command");
    var include: std.ArrayList(Oid) = .empty;
    for (request.commands) |c| {
        if (!c.new.isZero()) try include.append(arena, c.new);
    }
    var exclude: std.ArrayList(Oid) = .empty;
    for (remote_refs) |r| {
        if (r.unborn) continue;
        if (try repo.objectDatabase().exists(io, r.oid)) try exclude.append(arena, r.oid);
    }
    try exclude.appendSlice(arena, commons);
    // `before_send` is shown each object with its path, which a bitmap does
    // not say, and none that the commits below already hold elsewhere.
    const shown = options.before_send != null;
    var objects = try objectsToSend(gpa, io, repo.objectDatabase(), include.items, .{ .exclude = exclude.items, .use_bitmaps = !shown, .whole_edges = shown });
    defer objects.deinit();

    var remote_refs_pushed: std.ArrayList([]const u8) = .empty;
    for (request.commands) |c| {
        if (!c.new.isZero()) try remote_refs_pushed.append(arena, c.name);
    }
    if (options.before_send) |prepare| try prepare.run(gpa, io, repo, .{
        .remote = remote_name,
        .refs = remote_refs_pushed.items,
        .objects = objects.entries,
    });

    var with_objects = request;
    with_objects.objects = objects.entries;
    var report = try session.push(gpa, io, repo.objectDatabase(), with_objects);
    defer report.deinit();
    if (!report.unpack_ok) {
        outcome.unpack_ok = false;
        if (report.unpack_message) |m| outcome.unpack_message = try arena.dupe(u8, m);
    }
    if (report.stray_option) outcome.stray_option = true;
    var reported: std.StringHashMapUnmanaged(*const send_pack.RefReport) = .empty;
    for (report.refs) |*ref| {
        const entry = try reported.getOrPut(arena, ref.name);
        if (!entry.found_existing) entry.value_ptr.* = ref;
    }
    for (results) |*r| {
        if (r.status != .ok) continue;
        if (!report.unpack_ok) {
            r.status = .rejected_by_remote;
            r.message = outcome.unpack_message;
            continue;
        }
        // A ref the remote says nothing of failed, as git's send-pack
        // has it; a remote helper reports such a ref itself, as `no match`.
        const said = reported.get(r.remote_ref) orelse {
            r.status = .unreported;
            continue;
        };
        if (said.message) |m| r.message = try arena.dupe(u8, m);
        if (said.forced) r.forced = true;
        if (said.updates.len != 0) {
            const updates = try arena.alloc(send_pack.RefReport.Update, said.updates.len);
            for (said.updates, updates) |from, *to| {
                to.* = from;
                if (from.refname) |n| to.refname = try arena.dupe(u8, n);
            }
            r.updates = updates;
        }
        r.status = switch (said.status) {
            .ok => .ok,
            .rejected => .rejected_by_remote,
            .up_to_date => .up_to_date,
            .no_match => .no_match,
            .rejected_non_fast_forward => .rejected_non_fast_forward,
            .rejected_already_exists => .rejected_already_exists,
            .rejected_fetch_first => .rejected_fetch_first,
            .rejected_needs_force => .rejected_needs_force,
            .rejected_stale => .rejected_stale,
            .rejected_remote_updated => .rejected_remote_updated,
            .expecting_report => .unreported,
        };
    }
}

/// What a push sends past `options.exclude`, walked as git's pack-objects
/// walks it: with replace refs off.
fn objectsToSend(gpa: Allocator, io: Io, db: *odb_mod.Odb, include: []const Oid, options: object_walk.MissingOptions) Error!odb_mod.Odb.Collected {
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    return object_walk.missing(gpa, io, db, include, options);
}

/// The refspecs `push.default` asks for when none are named, as git's
/// `setup_default_push_refspecs` decides them; whether
/// `push.autoSetupRemote` asks for the branch's upstream to be set.
fn defaultRefspecs(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    remote_name: []const u8,
    specs: *std.ArrayList(Refspec),
) Error!bool {
    const config = repo.configuration();
    const mode = try remote_mod.pushDefault(config);
    if (mode == .nothing) return error.NoPushDestination;
    if (mode == .matching) {
        try specs.append(arena, try Refspec.parse(":", .push, repo.objectFormat()));
        return false;
    }
    const current = (try repo.refStore().currentBranch(gpa, io)) orelse return error.NoPushDestination;
    defer gpa.free(current);
    const branch_ref = try arena.print("refs/heads/{s}", .{current});
    var branch = try remote_mod.Branch.get(gpa, config, current);
    defer branch.deinit();
    const auto = try config.getBool("push.autosetupremote", false);
    const same_remote = std.mem.eql(u8, remote.name orelse remote_name, branch.fetchRemote(config));
    var dst = branch_ref;
    if (mode == .upstream) {
        if (!same_remote) return error.NotUpstreamRemote;
        dst = try arena.dupe(u8, try upstreamRef(&branch, branch_ref, auto));
    } else if (mode == .simple) {
        if (same_remote and !std.mem.eql(u8, branch_ref, try upstreamRef(&branch, branch_ref, auto))) return error.UpstreamNameDiffers;
    }
    try specs.append(arena, try Refspec.parse(try arena.print("{s}:{s}", .{ branch_ref, dst }), .push, repo.objectFormat()));
    // A default push of a branch with no upstream under
    // `push.autoSetupRemote` sets the one it pushes to.
    return auto and branch.merge.len == 0;
}

/// git's `get_upstream_ref`: the branch's one upstream, or under
/// `push.autoSetupRemote` its own name when it has none.
fn upstreamRef(branch: *const remote_mod.Branch, branch_ref: []const u8, auto: bool) Error![]const u8 {
    if (branch.merge.len == 0 and auto) return branch_ref;
    if (branch.merge.len == 0 or branch.remote == null) return error.NoUpstreamBranch;
    if (branch.merge.len != 1) return error.MultipleUpstreams;
    return branch.merge[0];
}

/// The names a short one matches: git's `count_refspec_match`. A match
/// outside heads and tags, named neither in full nor from below `refs/`, is
/// weak, and counts only when there is no other.
const Matches = struct {
    strong: usize = 0,
    weak: usize = 0,
    /// The last match counted of each kind.
    strong_name: []const u8 = "",
    weak_name: []const u8 = "",

    fn add(m: *Matches, abbrev: []const u8, name: []const u8) void {
        if (ref_names.refnameMatch(abbrev, name) == 0) return;
        const full = name.len == abbrev.len or abbrev.len + "refs/".len == name.len;
        if (full or std.mem.startsWith(u8, name, "refs/heads/") or std.mem.startsWith(u8, name, "refs/tags/")) {
            m.strong += 1;
            m.strong_name = name;
        } else {
            m.weak += 1;
            m.weak_name = name;
        }
    }

    fn count(m: Matches) usize {
        return if (m.strong != 0) m.strong else m.weak;
    }
};

/// The one name among `names` that `abbrev` names, or `null`; two, a branch
/// and a tag say, are refused, as git refuses to choose between them.
fn matchOne(abbrev: []const u8, names: []const []const u8) Error!?[]const u8 {
    var matches: Matches = .{};
    for (names) |name| matches.add(abbrev, name);
    return switch (matches.count()) {
        0 => null,
        1 => if (matches.strong != 0) matches.strong_name else matches.weak_name,
        else => error.AmbiguousRefspec,
    };
}

/// Refs by name, each with its value, so that asking for one costs a lookup
/// and not a walk of them all.
const ByName = std.StringHashMapUnmanaged(Oid);

/// The remote's refs by name; the names are the listing's.
fn byName(arena: Allocator, listed: []const protocol.RemoteRef) Allocator.Error!ByName {
    var map: ByName = .empty;
    try map.ensureTotalCapacity(arena, @intCast(listed.len));
    for (listed) |ref| {
        const entry = map.getOrPutAssumeCapacity(ref.name);
        if (!entry.found_existing) entry.value_ptr.* = ref.oid;
    }
    return map;
}

/// The remote's refs, as it listed them and by name.
const Theirs = struct { listed: []const protocol.RemoteRef, by_name: *const ByName };

/// What a listed ref names, or `null` for a symbolic one that ends at no
/// ref: git's listing leaves it out, so a refspec matching many passes it
/// over.
fn listedValue(gpa: Allocator, io: Io, repo: *Repository, entry: refs_mod.Named) Error!?Oid {
    if (entry.target == .direct) return entry.target.direct;
    const found = repo.refStore().resolve(gpa, io, entry.name) catch |err| switch (err) {
        error.SymbolicRefLoop => return null,
        else => |e| return e,
    };
    const resolved = found orelse return null;
    gpa.free(resolved.name);
    return resolved.oid;
}

const Source = struct {
    name: ?[]const u8,
    oid: Oid,
    /// The ref `name` ends at, itself when it is not symbolic: what the
    /// source is a branch or a tag by.
    ends_at: ?[]const u8 = null,
};

/// What a push source names here: `HEAD`, a ref as git abbreviates it, or
/// an object name.
fn resolveSource(arena: Allocator, gpa: Allocator, io: Io, repo: *Repository, local_names: []const []const u8, text: []const u8) Error!Source {
    if (std.mem.eql(u8, text, "HEAD")) {
        const head = (try repo.refStore().read(gpa, io, "HEAD")) orelse return error.SourceNotFound;
        switch (head) {
            .symbolic => |target| {
                defer gpa.free(target);
                const resolved = (try repo.refStore().resolve(gpa, io, target)) orelse return error.SourceNotFound;
                defer gpa.free(resolved.name);
                return .{ .name = try arena.dupe(u8, target), .oid = resolved.oid, .ends_at = try arena.dupe(u8, resolved.name) };
            },
            .direct => |oid| return .{ .name = null, .oid = oid },
        }
    }
    if (try matchOne(text, local_names)) |name| {
        const resolved = (try repo.refStore().resolve(gpa, io, name)) orelse return error.SourceNotFound;
        defer gpa.free(resolved.name);
        return .{ .name = name, .oid = resolved.oid, .ends_at = try arena.dupe(u8, resolved.name) };
    }
    if (text.len == repo.objectFormat().hexLen()) {
        const oid = Oid.parse(repo.objectFormat(), text) catch return error.SourceNotFound;
        if (try repo.objectDatabase().exists(io, oid)) return .{ .name = null, .oid = oid };
    }
    return error.SourceNotFound;
}

/// git's `match_push_refs`: every update the refspecs ask for.
fn matchRefs(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    local_refs: *const refs_mod.Store.Listing,
    remote_refs: Theirs,
    specs: []const Refspec,
    follow_tags: bool,
) Error![]const Update {
    var local_names: std.ArrayList([]const u8) = .empty;
    for (local_refs.entries) |e| try local_names.append(arena, try arena.dupe(u8, e.name));
    var remote_names: std.ArrayList([]const u8) = .empty;
    for (remote_refs.listed) |r| {
        if (std.mem.eql(u8, r.name, "HEAD")) continue;
        try remote_names.append(arena, try arena.dupe(u8, r.name));
    }

    var out: std.ArrayList(Update) = .empty;
    for (specs) |spec| {
        if (spec.negative) continue;
        if (spec.matching) {
            for (local_refs.entries, local_names.items) |entry, name| {
                if (!std.mem.startsWith(u8, name, "refs/heads/")) continue;
                if (!remote_refs.by_name.contains(name)) continue;
                const value = (try listedValue(gpa, io, repo, entry)) orelse continue;
                try out.append(arena, .{ .local_ref = name, .new = value, .remote_ref = name, .force = spec.force });
            }
            continue;
        }
        if (spec.pattern) {
            for (local_refs.entries, local_names.items) |entry, name| {
                const dst = (try spec.mapSource(arena, name)) orelse continue;
                const value = (try listedValue(gpa, io, repo, entry)) orelse continue;
                try out.append(arena, .{ .local_ref = name, .new = value, .remote_ref = dst, .force = spec.force });
            }
            continue;
        }
        if (spec.src.len == 0) {
            // `:dst`: a deletion of what the remote has.
            const dst_text = spec.dst.?;
            const dst = if (std.mem.startsWith(u8, dst_text, "refs/"))
                (if (remote_refs.by_name.contains(dst_text)) dst_text else null)
            else
                try matchOne(dst_text, remote_names.items);
            const name = dst orelse return error.RemoteRefNotFound;
            try out.append(arena, .{ .local_ref = null, .new = .zero(repo.objectFormat()), .remote_ref = try arena.dupe(u8, name), .force = spec.force });
            continue;
        }
        const src = try resolveSource(arena, gpa, io, repo, local_names.items, spec.src);
        const dst: []const u8 = blk: {
            const dst_text = spec.dst orelse break :blk src.name orelse return error.DestinationNotFullRefname;
            if (std.mem.startsWith(u8, dst_text, "refs/")) break :blk try arena.dupe(u8, dst_text);
            if (try matchOne(dst_text, remote_names.items)) |found| break :blk found;
            // git's `guess_ref`: a branch from a branch, a tag from a tag.
            // From anything else, a detached `HEAD` or an object's name, a
            // new name is not made up, however it was meant.
            const from = src.ends_at orelse return error.DestinationNotFullRefname;
            if (std.mem.startsWith(u8, from, "refs/heads/")) break :blk try arena.print("refs/heads/{s}", .{dst_text});
            if (std.mem.startsWith(u8, from, "refs/tags/")) break :blk try arena.print("refs/tags/{s}", .{dst_text});
            return error.DestinationNotFullRefname;
        };
        if (!ref_names.checkFormat(dst, .{})) return error.DestinationNotFullRefname;
        const under_refs = src.name != null and !std.mem.eql(u8, spec.src, "HEAD");
        try out.append(arena, .{ .local_ref = src.name, .new = src.oid, .remote_ref = dst, .force = spec.force, .source = if (under_refs) null else spec.src });
    }

    // Negative refspecs take away what they match, by source.
    var kept: std.ArrayList(Update) = .empty;
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    for (out.items) |u| {
        if (u.local_ref) |name| {
            if (refspec_mod.excluded(specs, name)) continue;
        }
        if ((try taken.getOrPut(arena, u.remote_ref)).found_existing) return error.ConflictingRefspecs;
        try kept.append(arena, u);
    }
    if (follow_tags) try addMissingTags(arena, gpa, io, repo, local_refs, remote_refs, &kept);
    return kept.items;
}

/// git's `add_missing_tags` (`--follow-tags`): each annotated tag here
/// the remote does not have, on a commit any ref the remote will have
/// after the push reaches, pushed to the same name.
fn addMissingTags(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    local_refs: *const refs_mod.Store.Listing,
    remote_refs: Theirs,
    updates: *std.ArrayList(Update),
) Error!void {
    // What the remote will have, and the tags it has.
    var tips: std.ArrayList(Oid) = .empty;
    var tip_set: Oid.Set = .empty;
    var their_tags: std.StringHashMapUnmanaged(void) = .empty;
    const Tips = struct {
        fn add(a: Allocator, i: Io, r: *Repository, list: *std.ArrayList(Oid), set: *Oid.Set, oid: Oid) Error!void {
            if (oid.isZero()) return;
            const commit = (try commitOf(i, r, oid)) orelse return;
            if ((try set.getOrPut(a, commit)).found_existing) return;
            try list.append(a, commit);
        }
    };
    var pushed: ByName = .empty;
    for (updates.items) |u| if (!u.new.isZero()) try pushed.put(arena, u.remote_ref, u.new);
    for (remote_refs.listed) |ref| {
        try Tips.add(arena, io, repo, &tips, &tip_set, pushed.get(ref.name) orelse ref.oid);
        if (std.mem.startsWith(u8, ref.name, "refs/tags/")) try their_tags.put(arena, ref.name, {});
    }
    for (updates.items) |u| if (!remote_refs.by_name.contains(u.remote_ref)) {
        try Tips.add(arena, io, repo, &tips, &tip_set, u.new);
        if (std.mem.startsWith(u8, u.remote_ref, "refs/tags/")) try their_tags.put(arena, u.remote_ref, {});
    };
    if (tips.items.len == 0) return;
    // The annotated tags here they lack, and the commits they are on.
    var names: std.ArrayList([]const u8) = .empty;
    var tags: std.ArrayList(Oid) = .empty;
    var commits: std.ArrayList(Oid) = .empty;
    for (local_refs.entries) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "refs/tags/") or their_tags.contains(entry.name)) continue;
        const oid = switch (entry.target) {
            .direct => |oid| oid,
            .symbolic => continue,
        };
        if ((try repo.objectDatabase().readHeader(io, oid)).type != .tag) continue;
        const commit = (try commitOf(io, repo, oid)) orelse continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
        try tags.append(arena, oid);
        try commits.append(arena, commit);
    }
    const reached = try rev_walk.reachableSubset(gpa, io, repo.objectDatabase(), .{ .from = tips.items, .to = commits.items }, .{});
    defer gpa.free(reached);
    for (names.items, tags.items, reached) |name, tag, yes| {
        if (!yes) continue;
        try updates.append(arena, .{ .local_ref = name, .new = tag, .remote_ref = name, .force = false });
    }
}

/// The order git sends `results`' commands in, as positions: the remote's
/// refs as it listed them, then those it lacks as they were matched, since
/// git's `match_push_refs` adds a new ref at the end of the remote's list.
fn sendOrder(arena: Allocator, results: []const RefResult, remote_refs: *const protocol.RefList) Allocator.Error![]const usize {
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    for (results, 0..) |r, i| try at.put(arena, r.remote_ref, i);
    var order: std.ArrayList(usize) = .empty;
    try order.ensureTotalCapacity(arena, results.len);
    for (remote_refs.refs) |r| {
        if (at.fetchRemove(r.name)) |entry| order.appendAssumeCapacity(entry.value);
    }
    for (results, 0..) |r, i| {
        if (at.contains(r.remote_ref)) order.appendAssumeCapacity(i);
    }
    return order.items;
}

/// git's `set_ref_status_for_push` for one update.
fn judge(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    remote: *const remote_mod.Remote,
    result: *RefResult,
    how: struct { force: bool, leases: []const Lease, if_includes: bool },
) Error!void {
    const deletion = result.new.isZero();
    if (!deletion and result.old.eql(result.new)) {
        result.status = .up_to_date;
        return;
    }
    var forced = how.force;
    var reject: ?RefResult.Status = null;
    // The first lease on the ref is the one that holds, as in git's
    // `apply_cas`.
    for (how.leases) |lease| {
        if (!std.mem.eql(u8, lease.ref, result.remote_ref)) continue;
        const tracking = if (lease.expect == null) try trackingValue(gpa, io, repo, remote, result.remote_ref) else null;
        const expected = lease.expect orelse tracking orelse Oid.zero(repo.objectFormat());
        result.expected = expected;
        if (!result.old.eql(expected)) {
            reject = .rejected_stale;
        } else if (how.if_includes and tracking != null and !try includesRemote(gpa, io, repo, remote, result)) {
            reject = .rejected_remote_updated;
        } else forced = true;
        break;
    }
    if (reject == null and !deletion and !result.old.isZero()) {
        if (std.mem.startsWith(u8, result.remote_ref, "refs/tags/")) {
            reject = .rejected_already_exists;
        } else if (!try repo.objectDatabase().exists(io, result.old)) {
            reject = .rejected_fetch_first;
        } else {
            const old_commit = try commitOf(io, repo, result.old);
            const new_commit = try commitOf(io, repo, result.new);
            if (old_commit == null or new_commit == null) {
                reject = .rejected_needs_force;
            } else if (!try rev_walk.isAncestor(gpa, io, repo.objectDatabase(), .{ .ancestor = old_commit.?, .descendant = new_commit.? }, .{})) {
                reject = .rejected_non_fast_forward;
            }
        }
    }
    // Forcing beats every refusal above — a stale lease too, when the
    // force came from `+` or `force` rather than from the lease — as in git.
    if (reject) |status| {
        if (forced) result.forced = true else result.status = status;
    }
}

/// The commit `oid` is or peels to, or `null` when it names something else
/// or nothing this repository has.
fn commitOf(io: Io, repo: *Repository, oid: Oid) Error!?Oid {
    return repo.objectDatabase().peelTo(io, oid, .commit) catch |err| switch (err) {
        error.ObjectNotFound => null,
        else => |e| e,
    };
}

/// git's `check_if_includes_upstream` and `is_reachable_in_reflog`:
/// whether the remote's value of `result`'s ref is in the log of the
/// local ref of that name, or reachable from a commit an entry of it
/// names, going back no further than the remote-tracking ref's newest
/// entry. Without such a local ref, nothing is asked.
fn includesRemote(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, result: *const RefResult) Error!bool {
    const store = repo.refStore();
    if ((try store.readOid(gpa, io, result.remote_ref)) == null) return true;
    const theirs = (try commitOf(io, repo, result.old)) orelse return false;
    const tracking = (try remote.trackingRef(gpa, result.remote_ref)) orelse return false;
    defer gpa.free(tracking);
    var tracking_log = try store.readLog(gpa, io, tracking);
    defer tracking_log.deinit();
    const since: i64 = if (tracking_log.entries.len == 0) 0 else tracking_log.entries[tracking_log.entries.len - 1].who.when_secs;
    var local_log = try store.readLog(gpa, io, result.remote_ref);
    defer local_log.deinit();
    var seen: std.ArrayList(Oid) = .empty;
    defer seen.deinit(gpa);
    var i = local_log.entries.len;
    while (i > 0) {
        i -= 1;
        const entry = local_log.entries[i];
        if (entry.new.eql(theirs)) return true;
        if (try commitOf(io, repo, entry.new)) |commit| try seen.append(gpa, commit);
        if (entry.who.when_secs < since) break;
    }
    for (seen.items) |commit| {
        if (try rev_walk.isAncestor(gpa, io, repo.objectDatabase(), .{ .ancestor = theirs, .descendant = commit }, .{})) return true;
    }
    return false;
}

fn trackingValue(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, remote_ref: []const u8) Error!?Oid {
    const name = (try remote.trackingRef(gpa, remote_ref)) orelse return null;
    defer gpa.free(name);
    const resolved = (try repo.refStore().resolve(gpa, io, name)) orelse return null;
    defer gpa.free(resolved.name);
    return resolved.oid;
}

/// git's `transport_update_tracking_ref`: the remote-tracking ref of the
/// ref pushed, or of each update the remote said it became, to the value
/// it said (a zero one deletes it).
fn updateTracking(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, result: *RefResult, options: Options) Error!void {
    if (result.updates.len == 0) return follow(gpa, io, repo, remote, result, .{ .remote_ref = result.remote_ref, .new = result.new }, options);
    for (result.updates) |u| {
        try follow(gpa, io, repo, remote, result, .{ .remote_ref = u.refname orelse result.remote_ref, .new = u.new orelse result.new }, options);
    }
}

/// `updateOneTracking`, the first failure kept in `result`: the remote has
/// the update whatever becomes of the ref here.
fn follow(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, result: *RefResult, moved: Moved, options: Options) Error!void {
    updateOneTracking(gpa, io, repo, remote, moved, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => |e| if (result.tracking_failed == null) {
            result.tracking_failed = e;
        },
    };
}

/// A remote ref and the value it now has.
const Moved = struct { remote_ref: []const u8, new: Oid };

fn updateOneTracking(gpa: Allocator, io: Io, repo: *Repository, remote: *const remote_mod.Remote, result: Moved, options: Options) Error!void {
    const name = (try remote.trackingRef(gpa, result.remote_ref)) orelse return;
    defer gpa.free(name);
    const current = try repo.refStore().resolve(gpa, io, name);
    defer if (current) |c| gpa.free(c.name);
    var tx = repo.beginRefs(options.hooks);
    defer tx.deinit(io);
    // git makes the transaction, and its hook is told, with nothing to
    // change too.
    if (result.new.isZero()) {
        if (current == null and options.hooks == null) return;
        try tx.delete(name, .any);
        // Deleting the ref deletes its log, in either format.
        try tx.commit(io, null);
        return;
    }
    if (options.hooks == null) if (current) |c| {
        if (c.oid.eql(result.new)) return;
    };
    try tx.update(name, .{ .direct = result.new }, .any);
    try tx.commit(io, .{ .who = options.who, .message = "update by push", .policy = repo.reflogPolicy() });
}

const testing = std.testing;
const shakedown = @import("shakedown");
const testgit = @import("../testing/git.zig");
const fetch_mod = @import("fetch.zig");
const submodule = @import("../submodule/submodule.zig");
const sub_changes = @import("../submodule/changes.zig");
const lent_runner = @import("../submodule/lent_runner.zig");
const testremote = @import("../testing/remote.zig");
const testnet = @import("../testing/net.zig");
const testtmp = @import("../testing/tmp.zig");

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1, .offset_minutes = 0 };

/// Two bare remotes with the same history, and two working repositories
/// with the same history and the same new work, each cloned from one of
/// them: git pushes one pair and relic the other.
const PushTwins = struct {
    gpa: Allocator,
    root: testtmp.Owned,
    root_path: []u8,
    env: std.process.Environ.Map,
    /// Settings git's push is run with, in front of the subcommand.
    git_settings: []const []const u8 = &.{},

    fn init(gpa: Allocator, io: Io) !PushTwins {
        var root = testing.tmpDir(.{ .iterate = true });
        errdefer root.cleanup();
        const root_path = try testremote.absolutePath(gpa, io, root.dir);
        errdefer gpa.free(root_path);
        var env = try testremote.environ(gpa);
        errdefer env.deinit();
        // Commits made in two places come out with the same names.
        try env.put("GIT_AUTHOR_DATE", "1700000000 +0000");
        try env.put("GIT_COMMITTER_DATE", "1700000000 +0000");
        var t: PushTwins = .{ .gpa = gpa, .root = .init(root), .root_path = root_path, .env = env };

        var source = try testremote.historyRepo(gpa, io, 3);
        defer source.deinit();
        const source_path = try testremote.absolutePath(gpa, io, source.dir);
        defer gpa.free(source_path);
        for ([_][]const u8{ "git", "relic" }) |who| {
            const bare = try gpa.print("{s}/remote-{s}.git", .{ root_path, who });
            defer gpa.free(bare);
            const work = try gpa.print("{s}/work-{s}", .{ root_path, who });
            defer gpa.free(work);
            try t.git(root.dir, &.{ "clone", "-q", "--bare", source_path, bare });
            try t.git(root.dir, &.{ "clone", "-q", bare, work });
        }
        // New work in the one, brought into the other whole, so both hold
        // the same objects under the same names.
        var work_git = try root.dir.openDir(io, "work-git", .{});
        defer work_git.close(io);
        try work_git.writeFile(io, .{ .sub_path = "new.txt", .data = "new work\n" });
        // Bytes that do not compress, so the pack is larger than a small
        // `http.postBuffer` and is sent in chunks.
        var noise: [16 * 1024]u8 = undefined;
        var state: u64 = 0x9e3779b97f4a7c15;
        for (&noise) |*b| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            b.* = @truncate(state);
        }
        try work_git.writeFile(io, .{ .sub_path = "noise.bin", .data = &noise });
        try t.git(work_git, &.{ "add", "-A" });
        try t.git(work_git, &.{ "commit", "-q", "-m", "new work" });
        try t.git(work_git, &.{ "branch", "feature" });
        try t.git(work_git, &.{ "tag", "-a", "v2", "-m", "two" });
        const work_git_path = try gpa.print("{s}/work-git", .{root_path});
        defer gpa.free(work_git_path);
        var work_relic = try root.dir.openDir(io, "work-relic", .{});
        defer work_relic.close(io);
        try t.git(work_relic, &.{ "fetch", "-q", "--update-head-ok", work_git_path, "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*" });
        try t.git(work_relic, &.{ "reset", "-q", "--hard" });
        return t;
    }

    fn deinit(t: *PushTwins) void {
        t.env.deinit();
        t.gpa.free(t.root_path);
        t.root.deinit();
        t.* = undefined;
    }

    fn git(t: *PushTwins, dir: Io.Dir, args: []const []const u8) !void {
        const out = try testremote.gitInputEnv(t.gpa, testing.io, dir, &t.env, args, "", true);
        t.gpa.free(out);
    }

    fn gitOut(t: *PushTwins, dir: Io.Dir, args: []const []const u8) ![]u8 {
        return testremote.gitInputEnv(t.gpa, testing.io, dir, &t.env, args, "", false) catch |err| switch (err) {
            error.GitFailed => t.gpa.dupe(u8, "failed"),
            else => err,
        };
    }

    /// Run the same thing in both remotes: a history moved on by someone
    /// else.
    fn inBothRemotes(t: *PushTwins, args: []const []const u8) !void {
        for ([_][]const u8{ "remote-git.git", "remote-relic.git" }) |name| {
            var dir = try t.root.borrow().dir.openDir(testing.io, name, .{});
            defer dir.close(testing.io);
            try t.git(dir, args);
        }
    }

    /// `git push <args>` in the one, `push` with `options` in the other;
    /// the remotes and the remote-tracking refs come out the same.
    fn pushBoth(t: *PushTwins, git_args: []const []const u8, options: Options) !Outcome {
        const io = testing.io;
        var work_git = try t.root.borrow().dir.openDir(io, "work-git", .{});
        defer work_git.close(io);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(t.gpa);
        try argv.appendSlice(t.gpa, t.git_settings);
        try argv.appendSlice(t.gpa, &.{ "push", "-q", "--porcelain" });
        try argv.appendSlice(t.gpa, git_args);
        const git_failed = if (testremote.gitInputEnv(t.gpa, io, work_git, &t.env, argv.items, "", false)) |out| blk: {
            t.gpa.free(out);
            break :blk false;
        } else |_| true;

        var work_relic = try t.root.borrow().dir.openDir(io, "work-relic", .{ .iterate = true });
        defer work_relic.close(io);
        var repo = try Repository.open(t.gpa, io, work_relic, .{});
        defer repo.deinit(io);
        var opts = options;
        opts.who = test_who;
        opts.means = .{ .programs = .{ .environ = &t.env }, .network = &testnet.network };
        var outcome = try push(t.gpa, io, &repo, "origin", opts);
        errdefer outcome.deinit();
        try expect.equal(git_failed, outcome.anyRejected());
        try t.expectSame();
        return outcome;
    }

    /// `git push <args>` fails in the one, `push` with `options` returns
    /// `wanted` in the other, and neither remote changed.
    fn refusedBoth(t: *PushTwins, git_args: []const []const u8, options: Options, wanted: anyerror) !void {
        const io = testing.io;
        var work_git = try t.root.borrow().dir.openDir(io, "work-git", .{});
        defer work_git.close(io);
        const argv = try std.mem.concat(t.gpa, []const u8, &.{ t.git_settings, &.{ "push", "-q", "--porcelain" }, git_args });
        defer t.gpa.free(argv);
        const said = try t.gitOut(work_git, argv);
        defer t.gpa.free(said);
        try testing.expectEqualStrings("failed", said);
        var work_relic = try t.root.borrow().dir.openDir(io, "work-relic", .{ .iterate = true });
        defer work_relic.close(io);
        var repo = try Repository.open(t.gpa, io, work_relic, .{});
        defer repo.deinit(io);
        var opts = options;
        opts.who = test_who;
        opts.means = .{ .programs = .{ .environ = &t.env }, .network = &testnet.network };
        try expect.failure(wanted, push(t.gpa, io, &repo, "origin", opts));
        try t.expectSame();
    }

    fn expectSame(t: *PushTwins) !void {
        const io = testing.io;
        const format = "--format=%(refname) %(objectname) %(symref)";
        for ([_][2][]const u8{ .{ "remote-git.git", "remote-relic.git" }, .{ "work-git", "work-relic" } }) |pair| {
            var a = try t.root.borrow().dir.openDir(io, pair[0], .{});
            defer a.close(io);
            var b = try t.root.borrow().dir.openDir(io, pair[1], .{});
            defer b.close(io);
            const theirs = try t.gitOut(a, &.{ "for-each-ref", format });
            defer t.gpa.free(theirs);
            const ours = try t.gitOut(b, &.{ "for-each-ref", format });
            defer t.gpa.free(ours);
            try testing.expectEqualStrings(theirs, ours);
        }
        var remote = try t.root.borrow().dir.openDir(io, "remote-relic.git", .{});
        defer remote.close(io);
        try t.git(remote, &.{ "fsck", "--strict", "--no-dangling" });
    }
};

test "a push leaves the remote and the remote-tracking refs as git push leaves them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();

    var first = try twins.pushBoth(&.{ "origin", "main", "feature", "v2" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "main", "feature", "v2" } });
    defer first.deinit();
    for (first.refs) |r| try expect.equal(RefResult.Status.ok, r.status);

    // Up to date, and a deletion.
    var second = try twins.pushBoth(&.{ "origin", "main", ":refs/heads/feature" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "main", ":refs/heads/feature" } });
    defer second.deinit();
    try expect.equal(RefResult.Status.up_to_date, second.refs[0].status);
    try expect.equal(RefResult.Status.ok, second.refs[1].status);

    // `push.default` of `simple`: the current branch, to its upstream.
    var simple = try twins.pushBoth(&.{}, .{ .means = .none, .hooks = null, .who = test_who });
    defer simple.deinit();
    try expect.equal(@as(usize, 1), simple.refs.len);
    try testing.expectEqualStrings("refs/heads/main", simple.refs[0].remote_ref);
}

test "a short name that is a branch and a tag is refused, to push, to push to and to delete, as git push refuses it" {
    const gpa = testing.allocator;
    var twins = try PushTwins.init(gpa, testing.io);
    defer twins.deinit();
    try twins.inBothRemotes(&.{ "branch", "both", "main" });
    try twins.inBothRemotes(&.{ "tag", "both", "main" });
    for ([_][]const u8{ ":both", "main:both", "+main:both" }) |refspec| {
        try twins.refusedBoth(&.{ "origin", refspec }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{refspec} }, error.AmbiguousRefspec);
    }
    try inBothWorks(&twins, &.{ "branch", "mine" });
    try inBothWorks(&twins, &.{ "tag", "mine" });
    try twins.refusedBoth(&.{ "origin", "mine" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"mine"} }, error.AmbiguousRefspec);
    // A remote-tracking ref of the name beside a branch is no second one.
    try inBothWorks(&twins, &.{ "update-ref", "refs/remotes/feature", "main" });
    var one = try twins.pushBoth(&.{ "origin", "feature" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"feature"} });
    defer one.deinit();
    try testing.expectEqualStrings("refs/heads/feature", one.refs[0].remote_ref);
}

test "a new name on the remote is guessed from a branch or a tag alone, as git push guesses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    try inBothWorks(&twins, &.{ "symbolic-ref", "refs/remotes/link", "refs/heads/main" });
    // Through a symbolic ref, the branch it ends at.
    var linked = try twins.pushBoth(&.{ "origin", "link:linked", "HEAD:headed", "refs/tags/v2:v3" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "link:linked", "HEAD:headed", "refs/tags/v2:v3" } });
    defer linked.deinit();
    for (linked.refs) |r| try expect.equal(RefResult.Status.ok, r.status);

    var work = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work.close(io);
    const tip = try twins.gitOut(work, &.{ "rev-parse", "main" });
    defer gpa.free(tip);
    const by_oid = try gpa.print("{s}:brandnew", .{std.mem.trimEnd(u8, tip, "\n")});
    defer gpa.free(by_oid);
    try inBothWorks(&twins, &.{ "checkout", "-q", "--detach" });
    for ([_][]const u8{ "HEAD:brandnew", by_oid, "refs/remotes/origin/main:brandnew" }) |refspec| {
        try twins.refusedBoth(&.{ "origin", refspec }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{refspec} }, error.DestinationNotFullRefname);
    }
}

test "a push.default git does not know sends nothing, as git push refuses it" {
    const gpa = testing.allocator;
    var twins = try PushTwins.init(gpa, testing.io);
    defer twins.deinit();
    // The current branch is one a `simple` push would send.
    for ([_][]const u8{ "nothign", "Current", "" }) |word| {
        try inBothWorks(&twins, &.{ "config", "push.default", word });
        try twins.refusedBoth(&.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who }, error.InvalidPushDefault);
    }
    try inBothWorks(&twins, &.{ "config", "push.default", "tracking" });
    var sent = try twins.pushBoth(&.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer sent.deinit();
    try testing.expectEqualStrings("refs/heads/main", sent.refs[0].remote_ref);
}

test "git 2.56, a push to a URL moves the remote-tracking refs of the one configured remote pushing there, as git's push moves them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    const git_url = try twins.gitOut(work_git, &.{ "config", "remote.origin.url" });
    defer gpa.free(git_url);
    var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{ .iterate = true });
    defer work_relic.close(io);
    const relic_url = try twins.gitOut(work_relic, &.{ "config", "remote.origin.url" });
    defer gpa.free(relic_url);

    try twins.git(work_git, &.{ "push", "-q", std.mem.trimEnd(u8, git_url, "\n"), "main", "feature" });
    var repo = try Repository.open(gpa, io, work_relic, .{});
    defer repo.deinit(io);
    var outcome = try push(gpa, io, &repo, std.mem.trimEnd(u8, relic_url, "\n"), .{ .hooks = null, .who = test_who, .refspecs = &.{ "main", "feature" }, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network } });
    defer outcome.deinit();
    try twins.expectSame();
    const tracked = try twins.gitOut(work_relic, &.{ "for-each-ref", "--format=%(refname)", "refs/remotes/origin/feature" });
    defer gpa.free(tracked);
    try testing.expectEqualStrings("refs/remotes/origin/feature\n", tracked);
}

/// Both working repositories' `branch.*` settings, the same.
fn expectSameBranchConfig(twins: *PushTwins) !void {
    const io = testing.io;
    var config: [2][]u8 = undefined;
    for ([_][]const u8{ "work-git", "work-relic" }, 0..) |name, i| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        config[i] = try twins.gitOut(dir, &.{ "config", "--get-regexp", "^branch\\." });
    }
    defer for (config) |text| twins.gpa.free(text);
    try testing.expectEqualStrings(config[0], config[1]);
}

/// The same git command in both working repositories.
fn inBothWorks(twins: *PushTwins, args: []const []const u8) !void {
    for ([_][]const u8{ "work-git", "work-relic" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(testing.io, name, .{});
        defer dir.close(testing.io);
        try twins.git(dir, args);
    }
}

test "push.followTags, --set-upstream and push.autoSetupRemote as git's, and a branch with no upstream refused as git refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // An annotated tag on a commit the remote has, one on the new work,
    // and a lightweight one, which is not followed.
    try inBothWorks(&twins, &.{ "tag", "-a", "reached", "-m", "reached", "HEAD~1" });
    try inBothWorks(&twins, &.{ "tag", "lightweight" });
    try inBothWorks(&twins, &.{ "config", "push.followTags", "true" });
    var followed = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
    defer followed.deinit();
    try expect.equal(@as(usize, 3), followed.refs.len);

    // `--set-upstream`.
    try inBothWorks(&twins, &.{ "branch", "topic" });
    var upstream = try twins.pushBoth(&.{ "--set-upstream", "origin", "topic" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"topic"}, .set_upstream = true });
    defer upstream.deinit();
    try expect.equal(@as(usize, 1), upstream.upstreams.len);
    try expectSameBranchConfig(&twins);

    // A branch of its own, with no upstream: refused under `simple`.
    try inBothWorks(&twins, &.{ "switch", "-q", "-c", "lone" });
    {
        var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
        defer work_git.close(io);
        const said = try twins.gitOut(work_git, &.{ "push", "-q", "origin" });
        defer gpa.free(said);
        try testing.expectEqualStrings("failed", said);
        var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
        defer work_relic.close(io);
        var repo = try Repository.open(gpa, io, work_relic, .{});
        defer repo.deinit(io);
        try expect.failure(error.NoUpstreamBranch, push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network } }));
    }
    // `push.autoSetupRemote`: pushed to its own name, and set to track it.
    try inBothWorks(&twins, &.{ "config", "push.autoSetupRemote", "true" });
    var auto = try twins.pushBoth(&.{"origin"}, .{ .means = .none, .hooks = null, .who = test_who });
    defer auto.deinit();
    try testing.expectEqualStrings("refs/heads/lone", auto.refs[0].remote_ref);
    try expectSameBranchConfig(&twins);
}

test "push.pushOption gives the push options when none are named, an empty one clearing those before it, as git's push reads it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    const hook =
        \\#!/bin/sh
        \\echo "count $GIT_PUSH_OPTION_COUNT" >>hook.log
        \\i=0
        \\while test $i -lt "${GIT_PUSH_OPTION_COUNT:-0}"; do eval "echo \"\$GIT_PUSH_OPTION_$i\"" >>hook.log; i=$((i + 1)); done
        \\
    ;
    try twins.inBothRemotes(&.{ "config", "receive.advertisePushOptions", "true" });
    for ([_][]const u8{ "remote-git.git", "remote-relic.git" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "hooks/pre-receive", .data = hook });
        if (builtin.target.os.tag != .windows) {
            const file = try dir.openFile(io, "hooks/pre-receive", .{});
            defer file.close(io);
            try file.setPermissions(io, .fromMode(0o755));
        }
    }
    for ([_][]const u8{ "dropped", "", "first", "second" }) |value| try inBothWorks(&twins, &.{ "config", "--add", "push.pushOption", value });
    var pushed = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
    defer pushed.deinit();
    try expectSameHookLogs(&twins, io);
    // Named ones take their place.
    var named = try twins.pushBoth(&.{ "--push-option", "named", "origin", "main:refs/heads/again" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main:refs/heads/again"}, .push_options = &.{"named"} });
    defer named.deinit();
    try expectSameHookLogs(&twins, io);
}

test "--force-if-includes and push.useForceIfIncludes refuse a lease the local ref's log never saw, as git's push refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // Someone else moves the remote's main, and both fetch it without
    // taking it in.
    for ([_][]const u8{ "remote-git.git", "remote-relic.git" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        const made = try twins.gitOut(dir, &.{ "commit-tree", "main^{tree}", "-p", "main", "-m", "elsewhere" });
        defer gpa.free(made);
        try twins.git(dir, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, made, "\n") });
    }
    try inBothWorks(&twins, &.{ "fetch", "-q", "origin" });
    const lease: []const Lease = &.{.{ .ref = "refs/heads/main" }};
    var refused = try twins.pushBoth(&.{ "--force-with-lease", "--force-if-includes", "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"}, .leases = lease, .force_if_includes = true });
    defer refused.deinit();
    try expect.equal(RefResult.Status.rejected_remote_updated, refused.refs[0].status);
    // Without it the lease alone holds, and the push goes.
    try inBothWorks(&twins, &.{ "config", "push.useForceIfIncludes", "true" });
    var by_setting = try twins.pushBoth(&.{ "--force-with-lease", "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"}, .leases = lease });
    defer by_setting.deinit();
    try expect.equal(RefResult.Status.rejected_remote_updated, by_setting.refs[0].status);
    // Once the local ref has been at the remote's value, a rewrite on top
    // of it goes.
    try inBothWorks(&twins, &.{ "reset", "-q", "--hard", "origin/main" });
    try inBothWorks(&twins, &.{ "commit", "-q", "--amend", "--allow-empty", "-m", "rewritten" });
    var forced = try twins.pushBoth(&.{ "--force-with-lease", "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"}, .leases = lease });
    defer forced.deinit();
    try expect.equal(RefResult.Status.ok, forced.refs[0].status);
}

test "push.negotiate leaves out what a negotiation finds the remote has, asking git's upload-pack as git's push asks it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    const fake = try testremote.fakeSsh(gpa, io, twins.root.borrow().dir);
    defer gpa.free(fake);
    for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
        var dir = try twins.root.borrow().dir.openDir(io, pair[0], .{});
        defer dir.close(io);
        const url = try gpa.print("example.invalid:{s}/{s}", .{ twins.root_path, pair[1] });
        defer gpa.free(url);
        try twins.git(dir, &.{ "remote", "set-url", "origin", url });
        try twins.git(dir, &.{ "config", "core.sshCommand", fake });
        try twins.git(dir, &.{ "config", "push.negotiate", "true" });
    }
    var heard: [2][]u8 = undefined;
    for ([_][]const u8{ "work-git", "work-relic" }, 0..) |name, i| {
        const trace = try gpa.print("{s}/negotiate-{d}", .{ twins.root_path, i });
        defer gpa.free(trace);
        try twins.env.put("GIT_TRACE_PACKET", trace);
        defer _ = twins.env.swapRemove("GIT_TRACE_PACKET");
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        if (i == 0) {
            try twins.git(dir, &.{ "push", "-q", "origin", "main" });
        } else {
            var repo = try Repository.open(gpa, io, dir, .{});
            defer repo.deinit(io);
            var outcome = try push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"main"} });
            defer outcome.deinit();
            try testing.expect(!outcome.anyRejected());
        }
        const traced = try Io.Dir.cwd().readFileAlloc(io, trace, gpa, .unlimited);
        defer gpa.free(traced);
        var said: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, traced, '\n');
        while (lines.next()) |line| {
            const at = std.mem.find(u8, line, "upload-pack< ") orelse continue;
            const text = std.mem.trimEnd(u8, line[at + "upload-pack< ".len ..], " ");
            if (std.mem.startsWith(u8, text, "have ") or std.mem.eql(u8, text, "wait-for-done") or std.mem.eql(u8, text, "0000")) try said.print(gpa, "{s}\n", .{text});
        }
        heard[i] = try said.toOwnedSlice(gpa);
    }
    defer for (heard) |text| gpa.free(text);
    try testing.expect(std.mem.find(u8, heard[0], "wait-for-done") != null);
    try testing.expectEqualStrings(heard[0], heard[1]);
    try twins.expectSame();
}

test "refusals are git's: non-fast-forward, fetch first, an existing tag, a stale lease, and atomic all or none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();

    // Someone else moved main on both remotes, and this side has not seen
    // it: fetch first. The tag v1 is there already.
    try twins.inBothRemotes(&.{ "update-ref", "refs/heads/elsewhere", "refs/heads/main" });
    try twins.inBothRemotes(&.{ "tag", "-f", "v2", "main" });
    var refused = try twins.pushBoth(&.{ "origin", "main", "v2" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "main", "v2" } });
    defer refused.deinit();
    try expect.equal(RefResult.Status.ok, refused.refs[0].status);
    try expect.equal(RefResult.Status.rejected_already_exists, refused.refs[1].status);

    // Someone else moved main on past this side's history: fetch first.
    for ([_][]const u8{ "remote-git.git", "remote-relic.git" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        const made = try twins.gitOut(dir, &.{ "commit-tree", "main^{tree}", "-p", "main", "-m", "elsewhere" });
        defer gpa.free(made);
        try twins.git(dir, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, made, "\n") });
    }
    var fetch_first = try twins.pushBoth(&.{ "origin", "feature:main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"feature:main"} });
    defer fetch_first.deinit();
    try expect.equal(RefResult.Status.rejected_fetch_first, fetch_first.refs[0].status);
    try twins.inBothRemotes(&.{ "update-ref", "refs/heads/main", "refs/heads/main~1" });

    // A history rewritten here: non-fast-forward, then forced.
    var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
    defer work_relic.close(io);
    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    for ([_]Io.Dir{ work_git, work_relic }) |dir| try twins.git(dir, &.{ "reset", "-q", "--hard", "main~2" });
    var non_ff = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
    defer non_ff.deinit();
    try expect.equal(RefResult.Status.rejected_non_fast_forward, non_ff.refs[0].status);

    // A lease on a value the remote no longer has is stale; on the value it
    // has, the update is forced.
    var stale = try twins.pushBoth(&.{ "origin", "--force-with-lease=refs/heads/main:refs/tags/v1", "main" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"main"},
        .leases = &.{.{ .ref = "refs/heads/main", .expect = try tagTarget(gpa, io, work_relic, "v1") }},
    });
    defer stale.deinit();
    try expect.equal(RefResult.Status.rejected_stale, stale.refs[0].status);
    var leased = try twins.pushBoth(&.{ "origin", "--force-with-lease=refs/heads/main", "main" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"main"},
        .leases = &.{.{ .ref = "refs/heads/main" }},
    });
    defer leased.deinit();
    try expect.equal(RefResult.Status.ok, leased.refs[0].status);
    try testing.expect(leased.refs[0].forced);

    // Two leases on the ref: the first one is asked, and it is stale.
    for ([_]Io.Dir{ work_git, work_relic }) |dir| try twins.git(dir, &.{ "commit", "-q", "--amend", "--allow-empty", "-m", "rewritten once more" });
    var twice = try twins.pushBoth(&.{ "origin", "--force-with-lease=refs/heads/main:refs/tags/v1", "--force-with-lease=refs/heads/main", "main" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"main"},
        .leases = &.{ .{ .ref = "refs/heads/main", .expect = try tagTarget(gpa, io, work_relic, "v1") }, .{ .ref = "refs/heads/main" } },
    });
    defer twice.deinit();
    try expect.equal(RefResult.Status.rejected_stale, twice.refs[0].status);

    // Atomic: one refused, none applied.
    var atomic = try twins.pushBoth(&.{ "origin", "--atomic", "feature", "v2" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "feature", "v2" }, .atomic = true });
    defer atomic.deinit();
    try expect.equal(RefResult.Status.atomic_failed, atomic.refs[0].status);
}

test "a remote-tracking ref that cannot follow leaves the push done and the others moved, as git push leaves them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // What is left of a branch the remote no longer has stands where the
    // new one's remote-tracking ref would be.
    try inBothWorks(&twins, &.{ "update-ref", "refs/remotes/origin/topic", "main" });
    try inBothWorks(&twins, &.{ "branch", "topic/fix" });
    var pushed = try twins.pushBoth(&.{ "--set-upstream", "origin", "topic/fix", "main", "feature" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{ "topic/fix", "main", "feature" },
        .set_upstream = true,
    });
    defer pushed.deinit();
    for (pushed.refs, 0..) |r, i| {
        try expect.equal(RefResult.Status.ok, r.status);
        try expect.equal(i == 0, r.tracking_failed != null);
    }
    try expect.equal(@as(usize, 3), pushed.upstreams.len);
    try expectSameBranchConfig(&twins);
}

test "a push of several refs sets their upstreams in the remote's order, and refuses two updates of one ref, as git push does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // The remote has `b` and `d`; `d` is there already.
    for ([_][]const u8{ "b", "d" }) |name| try twins.inBothRemotes(&.{ "branch", name, "main" });
    for ([_][]const u8{ "zz", "aa", "b" }) |name| try inBothWorks(&twins, &.{ "branch", name });
    try inBothWorks(&twins, &.{ "branch", "--no-track", "d", "origin/main" });
    var pushed = try twins.pushBoth(&.{ "--set-upstream", "origin", "zz", "d", "aa", "b" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{ "zz", "d", "aa", "b" },
        .set_upstream = true,
    });
    defer pushed.deinit();
    try expect.equal(@as(usize, 4), pushed.upstreams.len);
    for ([_][]const u8{ "b", "d", "zz", "aa" }, pushed.upstreams) |name, tracked| try testing.expectEqualStrings(name, tracked.branch);
    // The sections as they stand in the file.
    try expectSameBranchConfig(&twins);

    // One the remote has, and one it lacks.
    for ([_][2][]const u8{ .{ "main:b", "zz:b" }, .{ "main:refs/heads/new", "zz:refs/heads/new" } }) |specs| {
        var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
        defer work_git.close(io);
        const said = try twins.gitOut(work_git, &.{ "push", "-q", "origin", specs[0], specs[1] });
        defer gpa.free(said);
        try testing.expectEqualStrings("failed", said);
        var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
        defer work_relic.close(io);
        var repo = try Repository.open(gpa, io, work_relic, .{});
        defer repo.deinit(io);
        try expect.failure(error.ConflictingRefspecs, push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .refspecs = &specs, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network } }));
    }
}

test "an upstream that cannot be set leaves the push done and says so, and a dry run sets none, as git push does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // To two URLs, both reached whatever the configuration says after the
    // first.
    try inBothWorks(&twins, &.{ "branch", "topic" });
    for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
        var dir = try twins.root.borrow().dir.openDir(io, pair[0], .{});
        defer dir.close(io);
        const second = try gpa.print("{s}/second-{s}", .{ twins.root_path, pair[1] });
        defer gpa.free(second);
        const first = try gpa.print("{s}/{s}", .{ twins.root_path, pair[1] });
        defer gpa.free(first);
        try twins.git(dir, &.{ "clone", "-q", "--bare", first, second });
        try twins.git(dir, &.{ "config", "--add", "remote.origin.pushurl", first });
        try twins.git(dir, &.{ "config", "--add", "remote.origin.pushurl", second });
        try dir.writeFile(io, .{ .sub_path = ".git/config.lock", .data = "" });
    }
    var pushed = try twins.pushBoth(&.{ "--set-upstream", "origin", "topic" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"topic"}, .set_upstream = true });
    defer pushed.deinit();
    try expect.equal(@as(usize, 2), pushed.refs.len);
    for (pushed.refs) |r| {
        try expect.equal(RefResult.Status.ok, r.status);
        try testing.expect(r.upstream_failed != null);
    }
    try expect.equal(@as(usize, 0), pushed.upstreams.len);

    for ([_][]const u8{ "work-git", "work-relic" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        try dir.deleteFile(io, ".git/config.lock");
    }
    var dry = try twins.pushBoth(&.{ "--dry-run", "--recurse-submodules=only", "--set-upstream", "origin", "topic" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"topic"}, .set_upstream = true, .dry_run = true, .recurse_submodules = .only });
    defer dry.deinit();
    try expectSameBranchConfig(&twins);
    // A setting git dies on is met before anything is sent.
    try inBothWorks(&twins, &.{ "config", "branch.autoSetupRebase", "sometimes" });
    try twins.refusedBoth(&.{ "--set-upstream", "origin", "topic:late" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"topic:late"}, .set_upstream = true }, error.InvalidBranchSetting);
}

test "a symbolic ref that ends nowhere is left out of a push of many refs, and refused when named, as git push does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    for ([_][2][]const u8{
        .{ "refs/remotes/origin/HEAD", "refs/remotes/origin/renamed" },
        .{ "refs/remotes/origin/a", "refs/remotes/origin/b" },
        .{ "refs/remotes/origin/b", "refs/remotes/origin/a" },
        .{ "refs/heads/nowhere", "refs/heads/absent" },
    }) |pair| try inBothWorks(&twins, &.{ "symbolic-ref", pair[0], pair[1] });
    // The remote has a branch of that name, so `:` comes to it too.
    try twins.inBothRemotes(&.{ "update-ref", "refs/heads/nowhere", "main" });
    var all = try twins.pushBoth(&.{ "origin", "refs/*:refs/copy/*" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"refs/*:refs/copy/*"} });
    defer all.deinit();
    try testing.expect(all.refs.len != 0);
    var matching = try twins.pushBoth(&.{ "origin", ":" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{":"} });
    defer matching.deinit();

    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    const said = try twins.gitOut(work_git, &.{ "push", "-q", "origin", "refs/heads/nowhere" });
    defer gpa.free(said);
    try testing.expectEqualStrings("failed", said);
    var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{ .iterate = true });
    defer work_relic.close(io);
    var repo = try Repository.open(gpa, io, work_relic, .{});
    defer repo.deinit(io);
    try expect.failure(error.SourceNotFound, push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .refspecs = &.{"refs/heads/nowhere"}, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network } }));
}

test "a push of many packed refs opens no more files than a push of a few" {
    const gpa = testing.allocator;
    const io = testing.io;
    var opened: [2]u64 = undefined;
    for ([_]usize{ 10, 200 }, &opened) |tags, *count| {
        var target = try testremote.historyRepo(gpa, io, 1);
        defer target.deinit();
        var here = try testremote.historyRepo(gpa, io, 1);
        defer here.deinit();
        const target_path = try testremote.absolutePath(gpa, io, target.dir);
        defer gpa.free(target_path);
        // Annotated, with what each peels to beside it as git packs them, so
        // that listing them reads no object.
        const tag = try here.line(io, &.{ "rev-parse", "v1" });
        defer gpa.free(tag);
        const tagged = try here.line(io, &.{ "rev-parse", "v1^{commit}" });
        defer gpa.free(tagged);
        var packed_refs: std.ArrayList(u8) = .empty;
        defer packed_refs.deinit(gpa);
        try packed_refs.appendSlice(gpa, "# pack-refs with: peeled fully-peeled sorted \n");
        for (0..tags) |i| try packed_refs.print(gpa, "{s} refs/tags/many-{d:0>3}\n^{s}\n", .{ tag, i, tagged });
        for ([_]*testgit.Repo{ &target, &here }) |r| try r.writeFile(io, ".git/packed-refs", packed_refs.items);

        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        var repo = try Repository.open(gpa, faults.io(), here.dir, .{});
        defer repo.deinit(faults.io());
        faults.reset();
        var outcome = try push(gpa, faults.io(), &repo, target_path, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"refs/tags/many-*:refs/tags/many-*"} });
        defer outcome.deinit();
        try expect.equal(tags, outcome.refs.len);
        for (outcome.refs) |r| try expect.equal(RefResult.Status.up_to_date, r.status);
        count.* = faults.count(.dirOpenFile);
    }
    try expect.equal(opened[0], opened[1]);
}

fn tagTarget(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !Oid {
    var repo = try Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    const full = try gpa.print("refs/tags/{s}", .{name});
    defer gpa.free(full);
    const resolved = (try repo.refStore().resolve(gpa, io, full)).?;
    defer gpa.free(resolved.name);
    return (try repo.objectDatabase().peelTo(io, resolved.oid, .any)).?;
}

const PrePushSeen = struct {
    text: std.ArrayList(u8) = .empty,
    allow: bool = true,
    interface: PrePush = .{ .vtable = &.{ .run = run } },
    fn run(hook: *PrePush, remote: []const u8, url: []const u8, updates: []const PrePushUpdate) bool {
        _ = url;
        const self: *PrePushSeen = @fieldParentPtr("interface", hook);
        self.text.print(testing.allocator, "{s}\n", .{remote}) catch return false;
        for (updates) |u| {
            self.text.print(testing.allocator, "{s} {f} {s} {f}\n", .{ u.local_ref, u.local_oid, u.remote_ref, u.remote_oid }) catch return false;
        }
        return self.allow;
    }
};

test "the pre-push hook point is shown what git's pre-push hook is shown, and can stop the push" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();

    // git's own hook, noting its arguments and its input.
    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    const hook_log = try gpa.print("{s}/pre-push.log", .{twins.root_path});
    defer gpa.free(hook_log);
    const hook_data = try gpa.print("{s}\n", .{hook_log});
    defer gpa.free(hook_data);
    try testgit.fixtureHook(gpa, io, work_git, ".git/hooks/pre-push", "record_stdin", hook_data);
    twins.git_settings = &.{ "-c", "core.hooksPath=.git/hooks" };

    var seen: PrePushSeen = .{};
    defer seen.text.deinit(gpa);
    var outcome = try twins.pushBoth(&.{ "origin", "main", "feature" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{ "main", "feature" },
        .pre_push = &seen.interface,
    });
    outcome.deinit();
    const theirs = try twins.root.borrow().dir.readFileAlloc(io, "pre-push.log", gpa, .unlimited);
    defer gpa.free(theirs);
    try testing.expectEqualStrings(theirs, seen.text.items);

    // Refused by the hook point, nothing is sent.
    seen.allow = false;
    var work_relic = try twins.root.borrow().dir.openDir(io, "work-relic", .{ .iterate = true });
    defer work_relic.close(io);
    var repo = try Repository.open(gpa, io, work_relic, .{});
    defer repo.deinit(io);
    try expect.failure(error.PrePushRefused, push(gpa, io, &repo, "origin", .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{"v2"},
        .pre_push = &seen.interface,
    }));
    var remote = try twins.root.borrow().dir.openDir(io, "remote-relic.git", .{});
    defer remote.close(io);
    const tags = try twins.gitOut(remote, &.{ "tag", "-l", "v2" });
    defer gpa.free(tags);
    try testing.expectEqualStrings("", tags);
}

test "the pre-push hook point is not shown a ref refused under --force-if-includes, as git's pre-push hook is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    // The remote's main moves elsewhere, and both fetch it without taking
    // it in.
    for ([_][]const u8{ "remote-git.git", "remote-relic.git" }) |name| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        const made = try twins.gitOut(dir, &.{ "commit-tree", "main^{tree}", "-p", "main", "-m", "elsewhere" });
        defer gpa.free(made);
        try twins.git(dir, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, made, "\n") });
    }
    try inBothWorks(&twins, &.{ "fetch", "-q", "origin" });

    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    const hook_data = try gpa.print("{s}/pre-push.log\n", .{twins.root_path});
    defer gpa.free(hook_data);
    try testgit.fixtureHook(gpa, io, work_git, ".git/hooks/pre-push", "record_stdin", hook_data);
    twins.git_settings = &.{ "-c", "core.hooksPath=.git/hooks" };
    var seen: PrePushSeen = .{};
    defer seen.text.deinit(gpa);
    var outcome = try twins.pushBoth(&.{ "--force-with-lease=main", "--force-if-includes", "origin", "main", "feature" }, .{
        .means = .none,
        .hooks = null,
        .who = test_who,
        .refspecs = &.{ "main", "feature" },
        .leases = &.{.{ .ref = "refs/heads/main" }},
        .force_if_includes = true,
        .pre_push = &seen.interface,
    });
    defer outcome.deinit();
    try expect.equal(RefResult.Status.rejected_remote_updated, outcome.refs[0].status);
    const theirs = try twins.root.borrow().dir.readFileAlloc(io, "pre-push.log", gpa, .unlimited);
    defer gpa.free(theirs);
    try testing.expectEqualStrings(theirs, seen.text.items);
}

test "a push over ssh and over HTTP leaves the remote as git push leaves it" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |over_http| {
        var twins = try PushTwins.init(gpa, io);
        defer twins.deinit();
        const fake = try testremote.fakeSsh(gpa, io, twins.root.borrow().dir);
        defer gpa.free(fake);
        var server: ?*testremote.HttpServer = null;
        defer if (server) |s| s.stop();
        if (over_http) server = try testremote.HttpServer.start(gpa, io, twins.root.borrow().dir, .{});
        const ssh_path = try gpa.dupe(u8, twins.root_path);
        defer gpa.free(ssh_path);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ssh_path, '\\', '/');
        for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
            var work = try twins.root.borrow().dir.openDir(io, pair[0], .{});
            defer work.close(io);
            var remote_dir = try twins.root.borrow().dir.openDir(io, pair[1], .{});
            defer remote_dir.close(io);
            try twins.git(remote_dir, &.{ "config", "http.receivepack", "true" });
            const url = if (server) |s|
                try s.url(gpa, pair[1])
            else
                try gpa.print("ssh://example.invalid{s}{s}/{s}", .{ if (builtin.target.os.tag == .windows) "/" else "", ssh_path, pair[1] });
            defer gpa.free(url);
            try twins.git(work, &.{ "remote", "set-url", "origin", url });
            try twins.git(work, &.{ "config", "core.sshCommand", fake });
            // Small enough that the push is sent in chunks as it is written.
            try twins.git(work, &.{ "config", "http.postBuffer", "1024" });
        }
        var outcome = try twins.pushBoth(&.{ "origin", "main", "feature", "v2", ":refs/heads/side" }, .{
            .means = .none,
            .hooks = null,
            .who = test_who,
            .refspecs = &.{ "main", "feature", "v2", ":refs/heads/side" },
        });
        defer outcome.deinit();
        for (outcome.refs) |r| try expect.equal(RefResult.Status.ok, r.status);
    }
}

test "a push to a server that asks for a credential only at the service's POST is made with it, sent whole or in chunks, as git's is" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |chunked| {
        var twins = try PushTwins.init(gpa, io);
        defer twins.deinit();
        const root = twins.root.borrow().dir;
        const server = try testremote.HttpServer.start(gpa, io, root, .{ .basic_auth = .{ .user = "ada", .password = "secret" }, .post_auth_only = true });
        defer server.stop();
        const line = try gpa.print("http://ada:secret@127.0.0.1:{d}\n", .{server.port});
        defer gpa.free(line);
        try root.writeFile(io, .{ .sub_path = "credentials", .data = line });
        const root_path = try gpa.dupe(u8, twins.root_path);
        defer gpa.free(root_path);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, root_path, '\\', '/');
        const helper = try gpa.print("store --file={s}/credentials", .{root_path});
        defer gpa.free(helper);
        // More than git's smallest `http.postBuffer`, in bytes that do not
        // compress.
        const noise = try gpa.alloc(u8, 128 * 1024);
        defer gpa.free(noise);
        var random: std.Random.DefaultPrng = .init(7);
        random.random().bytes(noise);
        for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
            var work = try root.openDir(io, pair[0], .{});
            defer work.close(io);
            var remote_dir = try root.openDir(io, pair[1], .{});
            defer remote_dir.close(io);
            try twins.git(remote_dir, &.{ "config", "http.receivepack", "true" });
            const url = try server.url(gpa, pair[1]);
            defer gpa.free(url);
            try twins.git(work, &.{ "remote", "set-url", "origin", url });
            try twins.git(work, &.{ "config", "credential.helper", helper });
            if (!chunked) continue;
            try twins.git(work, &.{ "config", "http.postBuffer", "65520" });
            try work.writeFile(io, .{ .sub_path = "large.bin", .data = noise });
            try twins.git(work, &.{ "add", "-A" });
            try twins.git(work, &.{ "commit", "-q", "-m", "large" });
        }
        var outcome = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
        defer outcome.deinit();
        try expect.equal(RefResult.Status.ok, outcome.refs[0].status);
        // A request sent whole is sent again with the credential; one sent
        // in chunks is not begun before a small one was let in.
        const log = try server.requests(gpa);
        defer gpa.free(log);
        const refused = "POST /remote-relic.git/git-receive-pack -\n";
        const taken = "POST /remote-relic.git/git-receive-pack auth\n";
        try expect.equal(@as(usize, 1), std.mem.count(u8, log, refused));
        try expect.equal(@as(usize, if (chunked) 2 else 1), std.mem.count(u8, log, taken));
    }
}

test "a proc-receive hook's report-status-v2 options move the remote-tracking refs they name, as git's push moves them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const reports = [_][]const u8{
        // One update, renamed and given its value.
        "ok refs/for/main\noption refname refs/heads/topic\noption new-oid {new}\noption forced-update\n",
        // Two updates of one command, the second to the old value: zero, a
        // deletion of what tracks it.
        "ok refs/for/main\noption refname refs/heads/main\noption old-oid {old}\noption new-oid {new}\nok refs/for/main\noption refname refs/heads/feature\noption new-oid {old}\n",
        // An `ok` with no options is the ref itself.
        "ok refs/for/main\n",
        "ng refs/for/main not today\n",
    };
    for (reports) |answer| {
        var twins = try PushTwins.init(gpa, io);
        defer twins.deinit();
        const fake = try testremote.fakeSsh(gpa, io, twins.root.borrow().dir);
        defer gpa.free(fake);
        const ssh_path = try gpa.dupe(u8, twins.root_path);
        defer gpa.free(ssh_path);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ssh_path, '\\', '/');
        for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
            var work = try twins.root.borrow().dir.openDir(io, pair[0], .{});
            defer work.close(io);
            var remote_dir = try twins.root.borrow().dir.openDir(io, pair[1], .{});
            defer remote_dir.close(io);
            try twins.git(remote_dir, &.{ "config", "receive.procReceiveRefs", "refs/for" });
            try testgit.fixtureHook(gpa, io, remote_dir, "hooks/proc-receive", "proc_receive", answer);
            const url = try gpa.print("ssh://example.invalid{s}{s}/{s}", .{ if (builtin.target.os.tag == .windows) "/" else "", ssh_path, pair[1] });
            defer gpa.free(url);
            try twins.git(work, &.{ "remote", "set-url", "origin", url });
            try twins.git(work, &.{ "config", "core.sshCommand", fake });
        }
        errdefer std.debug.print("{s}\n", .{answer});
        var outcome = try twins.pushBoth(&.{ "origin", "main:refs/for/main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main:refs/for/main"} });
        defer outcome.deinit();
    }
}

/// What a remote's `pre-receive` hook says of a push certificate, to
/// `hook.log`: its status, signer, key and nonce status, and its text with
/// the time, the nonce and the remote's own name left out.
const cert_hook =
    \\#!/bin/sh
    \\cat >/dev/null
    \\if test -z "$GIT_PUSH_CERT"; then echo "no certificate" >>hook.log; exit 0; fi
    \\echo "$GIT_PUSH_CERT_STATUS $GIT_PUSH_CERT_SIGNER $GIT_PUSH_CERT_KEY ${GIT_PUSH_CERT_NONCE:+nonce} $GIT_PUSH_CERT_NONCE_STATUS" >>hook.log
    \\git cat-file blob "$GIT_PUSH_CERT" | sed -e '/^-----BEGIN/,$d' -e 's/^\(pusher [^ ]*\) .*/\1/' -e 's/remote-[a-z]*\.git/remote.git/' -e 's/^nonce .*/nonce/' >>hook.log
    \\
;

/// Both remotes reached as `url_of` names them, through the fake `ssh`,
/// asking for a certificate when `seed`, which an SSH key made beside
/// them signs and they know.
fn signedTwins(twins: *PushTwins, io: Io, server: ?*testremote.HttpServer, seed: bool) !void {
    const gpa = twins.gpa;
    const fake = try testremote.fakeSsh(gpa, io, twins.root.borrow().dir);
    defer gpa.free(fake);
    const key = try gpa.print("{s}/signer", .{twins.root_path});
    defer gpa.free(key);
    gpa.free(try testgit.runSigner(gpa, io, .{ .argv = &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "signer", "-f", key }, .environ_map = &twins.env }));
    const public_path = try gpa.print("{s}.pub", .{key});
    defer gpa.free(public_path);
    const public = try input.file(io, Io.Dir.cwd(), public_path, gpa, .test_record);
    defer gpa.free(public);
    const allowed = try gpa.print("signer@example.com namespaces=\"git\" {s}", .{public});
    defer gpa.free(allowed);
    try twins.root.borrow().dir.writeFile(io, .{ .sub_path = "allowed", .data = allowed });
    const allowed_path = try gpa.print("{s}/allowed", .{twins.root_path});
    defer gpa.free(allowed_path);
    const ssh_path = try gpa.dupe(u8, twins.root_path);
    defer gpa.free(ssh_path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ssh_path, '\\', '/');
    for ([_][2][]const u8{ .{ "work-git", "remote-git.git" }, .{ "work-relic", "remote-relic.git" } }) |pair| {
        var work = try twins.root.borrow().dir.openDir(io, pair[0], .{});
        defer work.close(io);
        var remote_dir = try twins.root.borrow().dir.openDir(io, pair[1], .{});
        defer remote_dir.close(io);
        if (seed) {
            try twins.git(remote_dir, &.{ "config", "receive.certNonceSeed", "a seed" });
            // Over HTTP each request is a receive-pack of its own, a second
            // apart at most.
            try twins.git(remote_dir, &.{ "config", "receive.certNonceSlop", "60" });
        }
        try twins.git(remote_dir, &.{ "config", "receive.advertisePushOptions", "true" });
        try twins.git(remote_dir, &.{ "config", "http.receivepack", "true" });
        try twins.git(remote_dir, &.{ "config", "gpg.ssh.allowedSignersFile", allowed_path });
        try remote_dir.writeFile(io, .{ .sub_path = "hooks/pre-receive", .data = cert_hook });
        if (builtin.target.os.tag != .windows) {
            const hook = try remote_dir.openFile(io, "hooks/pre-receive", .{});
            defer hook.close(io);
            try hook.setPermissions(io, .fromMode(0o755));
        }
        const url = if (server) |s|
            try s.url(gpa, pair[1])
        else
            try gpa.print("ssh://example.invalid{s}{s}/{s}", .{ if (builtin.target.os.tag == .windows) "/" else "", ssh_path, pair[1] });
        defer gpa.free(url);
        try twins.git(work, &.{ "remote", "set-url", "origin", url });
        try twins.git(work, &.{ "config", "core.sshCommand", fake });
        try twins.git(work, &.{ "config", "gpg.format", "ssh" });
        try twins.git(work, &.{ "config", "user.signingKey", key });
    }
}

/// The two remotes' `hook.log`s, alike.
fn expectSameHookLogs(twins: *PushTwins, io: Io) !void {
    var logs: [2][]u8 = undefined;
    for ([_][]const u8{ "remote-git.git", "remote-relic.git" }, 0..) |name, i| {
        var dir = try twins.root.borrow().dir.openDir(io, name, .{});
        defer dir.close(io);
        logs[i] = try input.file(io, dir, "hook.log", twins.gpa, .test_record);
    }
    defer for (logs) |l| twins.gpa.free(l);
    try testing.expectEqualStrings(logs[0], logs[1]);
}

test "a signed push carries a certificate git's receive-pack checks, as git's push signs it, over ssh and HTTP" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |over_http| {
        var twins = try PushTwins.init(gpa, io);
        defer twins.deinit();
        var server: ?*testremote.HttpServer = null;
        defer if (server) |s| s.stop();
        if (over_http) server = try testremote.HttpServer.start(gpa, io, twins.root.borrow().dir, .{});
        try signedTwins(&twins, io, server, true);
        var outcome = try twins.pushBoth(&.{ "--signed", "-o", "an option", "origin", "main", "feature", ":refs/heads/side" }, .{
            .means = .none,
            .refspecs = &.{ "main", "feature", ":refs/heads/side" },
            .push_options = &.{"an option"},
            .signed = .always,
            .hooks = null,
            .who = test_who,
        });
        defer outcome.deinit();
        try expectSameHookLogs(&twins, io);
        const log = try twins.root.borrow().dir.readFileAlloc(io, "remote-relic.git/hook.log", gpa, .unlimited);
        defer gpa.free(log);
        try testing.expect(std.mem.startsWith(u8, log, "G signer@example.com SHA256:"));
        try testing.expect(std.mem.find(u8, log, " nonce OK\n") != null);
    }
}

test "push.gpgSign signs a push, and a server asking for no certificate takes one only if asked, as git's push decides" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    try signedTwins(&twins, io, null, false);
    // Asked only if the server asks: sent unsigned, with git's warning.
    {
        var warnings: warning.Warnings = .init(gpa);
        defer warnings.deinit();
        twins.git_settings = &.{ "-c", "push.gpgSign=if-asked" };
        var outcome = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .refspecs = &.{"main"}, .signed = .if_asked, .warnings = &warnings, .hooks = null, .who = test_who });
        defer outcome.deinit();
        try expect.equal(@as(usize, 1), warnings.items.items.len);
        try expect.equal(warning.Warning.push_cert_not_asked, warnings.items.items[0]);
        try expectSameHookLogs(&twins, io);
    }
    var work = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
    defer work.close(io);
    var repo = try Repository.open(gpa, io, work, .{});
    defer repo.deinit(io);
    // Signed always: git's push refuses, and so does this, from the
    // setting as from the option.
    var work_git = try twins.root.borrow().dir.openDir(io, "work-git", .{});
    defer work_git.close(io);
    const refused = try twins.gitOut(work_git, &.{ "push", "--signed", "origin", "feature" });
    defer gpa.free(refused);
    try testing.expectEqualStrings("failed", refused);
    try expect.failure(error.SignedPushUnsupported, push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"feature"}, .signed = .always }));
    for ([_][2][]const u8{ .{ "true", "SignedPushUnsupported" }, .{ "sometimes", "InvalidPushGpgSign" } }) |case| {
        try twins.git(work, &.{ "config", "push.gpgSign", case[0] });
        var configured = try Repository.open(gpa, io, work, .{});
        defer configured.deinit(io);
        const got = push(gpa, io, &configured, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"feature"} });
        if (got) |pushed| {
            var outcome = pushed;
            outcome.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqualStrings(case[1], @errorName(err));
    }
}

test "under transfer.advertiseSID a push and a fetch name their session to a server that takes one, as git's do" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    const fake = try testremote.fakeSsh(gpa, io, twins.root.borrow().dir);
    defer gpa.free(fake);
    // git's servers write what they were told to their trace2 log.
    const events = try gpa.print("{s}/events", .{twins.root_path});
    defer gpa.free(events);
    try twins.env.put("GIT_TRACE2_EVENT", events);
    var remote_dir = try twins.root.borrow().dir.openDir(io, "remote-relic.git", .{});
    defer remote_dir.close(io);
    try twins.git(remote_dir, &.{ "config", "transfer.advertiseSID", "true" });
    var work = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
    defer work.close(io);
    const ssh_path = try gpa.dupe(u8, twins.root_path);
    defer gpa.free(ssh_path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ssh_path, '\\', '/');
    const url = try gpa.print("ssh://example.invalid{s}{s}/remote-relic.git", .{ if (builtin.target.os.tag == .windows) "/" else "", ssh_path });
    defer gpa.free(url);
    try twins.git(work, &.{ "remote", "set-url", "origin", url });
    try twins.git(work, &.{ "config", "core.sshCommand", fake });
    try twins.git(work, &.{ "config", "transfer.advertiseSID", "true" });
    var repo = try Repository.open(gpa, io, work, .{});
    defer repo.deinit(io);
    var pushed = try push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"main:refs/heads/sid"} });
    defer pushed.deinit();
    for ([_][]const u8{ "2", "0" }) |version| {
        try twins.git(work, &.{ "config", "protocol.version", version });
        // Something new there, for the fetch to ask for.
        const made = try twins.gitOut(remote_dir, &.{ "commit-tree", "main^{tree}", "-p", "main", "-m", version });
        defer gpa.free(made);
        try twins.git(remote_dir, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, made, "\n") });
        var reopened = try Repository.open(gpa, io, work, .{});
        defer reopened.deinit(io);
        var fetched = try fetch_mod.fetch(gpa, io, &reopened, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"refs/heads/main:refs/heads/fetched"} });
        fetched.deinit();
    }
    const log = try Io.Dir.cwd().readFileAlloc(io, events, gpa, .unlimited);
    defer gpa.free(log);
    // receive-pack's, and upload-pack's in v0 and v2: relic's id each time.
    var told: usize = 0;
    var it = std.mem.splitSequence(u8, log, "\"key\":\"client-sid\",\"value\":\"");
    _ = it.next();
    while (it.next()) |rest| {
        const end = std.mem.findScalar(u8, rest, '"') orelse continue;
        try testing.expect(std.mem.find(u8, rest[0..end], "Z-R") != null);
        told += 1;
    }
    try expect.equal(@as(usize, 3), told);
}

test "a push goes through the proxy it is given, and past the configured one when given none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    testgit.withoutProxies(&twins.env);
    const server = try testremote.HttpServer.start(gpa, io, twins.root.borrow().dir, .{});
    defer server.stop();
    const proxy = try testremote.Proxy.start(gpa, io, null);
    defer proxy.stop();
    const proxy_url = try proxy.url(gpa);
    defer gpa.free(proxy_url);
    var remote_dir = try twins.root.borrow().dir.openDir(io, "remote-relic.git", .{});
    defer remote_dir.close(io);
    try twins.git(remote_dir, &.{ "config", "http.receivepack", "true" });
    var work = try twins.root.borrow().dir.openDir(io, "work-relic", .{});
    defer work.close(io);
    const url = try server.url(gpa, "remote-relic.git");
    defer gpa.free(url);
    try twins.git(work, &.{ "remote", "set-url", "origin", url });
    try twins.git(work, &.{ "config", "http.proxy", "http://127.0.0.1:9/" });
    var repo = try Repository.open(gpa, io, work, .{});
    defer repo.deinit(io);
    {
        var outcome = try push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"main"}, .proxy = .{ .url = proxy_url } });
        defer outcome.deinit();
        for (outcome.refs) |r| try expect.equal(RefResult.Status.ok, r.status);
        const seen = try proxy.take(gpa);
        defer gpa.free(seen);
        try testing.expect(seen.len != 0);
    }
    {
        var outcome = try push(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &twins.env }, .network = &testnet.network }, .refspecs = &.{"feature"}, .proxy = .none });
        defer outcome.deinit();
        for (outcome.refs) |r| try expect.equal(RefResult.Status.ok, r.status);
        const seen = try proxy.take(gpa);
        defer gpa.free(seen);
        try expect.equal(@as(usize, 0), seen.len);
    }
}

test "a repository on this machine refuses its checked-out branch as receive-pack does, and one with hooks is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var target = try testremote.historyRepo(gpa, io, 2);
    defer target.deinit();
    const target_path = try testremote.absolutePath(gpa, io, target.dir);
    defer gpa.free(target_path);

    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    try here.addRemote(io, "origin", target_path);
    try here.exec(io, &.{ "fetch", "-q", "origin" });
    try here.exec(io, &.{ "checkout", "-q", "-b", "main", "origin/main" });
    try here.writeFile(io, "mine.txt", "mine\n");
    try here.exec(io, &.{ "add", "-A" });
    try here.exec(io, &.{ "commit", "-q", "-m", "mine" });

    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    var outcome = try push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "main", "main:refs/heads/other" } });
    defer outcome.deinit();
    try expect.equal(RefResult.Status.rejected_by_remote, outcome.refs[0].status);
    try testing.expectEqualStrings("branch is currently checked out", outcome.refs[0].message.?);
    try expect.equal(RefResult.Status.ok, outcome.refs[1].status);
    // git refuses the same.
    here.report_failures = false;
    try expect.failure(error.GitFailed, here.exec(io, &.{ "push", "-q", "origin", "main" }));

    // The same through its git directory, whose working tree is beside it,
    // and through another worktree of it.
    try target.exec(io, &.{ "worktree", "add", "-q", "linked" });
    for ([_][]const u8{ ".git", "linked" }) |sub_path| {
        errdefer std.log.err("through {s}", .{sub_path});
        const path = try gpa.print("{s}/{s}", .{ target_path, sub_path });
        defer gpa.free(path);
        try here.exec(io, &.{ "remote", "set-url", "origin", path });
        var configured = try Repository.open(gpa, io, here.dir, .{});
        defer configured.deinit(io);
        const refspecs: []const []const u8 = &.{ "main", "main:refs/heads/linked" };
        var refused = try push(gpa, io, &configured, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = refspecs });
        defer refused.deinit();
        for (refused.refs) |r| {
            try expect.equal(RefResult.Status.rejected_by_remote, r.status);
            try testing.expectEqualStrings("branch is currently checked out", r.message.?);
        }
        for (refspecs) |refspec| try expect.failure(error.GitFailed, here.exec(io, &.{ "push", "-q", "origin", refspec }));
    }
    // updateInstead brings that working tree along.
    {
        try target.setConfig(io, "receive.denyCurrentBranch", "updateInstead");
        const path = try gpa.print("{s}/.git", .{target_path});
        defer gpa.free(path);
        try here.exec(io, &.{ "remote", "set-url", "origin", path });
        var configured = try Repository.open(gpa, io, here.dir, .{});
        defer configured.deinit(io);
        var moved = try push(gpa, io, &configured, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
        defer moved.deinit();
        try expect.equal(RefResult.Status.ok, moved.refs[0].status);
        const brought = try target.readFile(io, "mine.txt");
        defer gpa.free(brought);
        try testing.expectEqualStrings("mine\n", brought);
        try target.exec(io, &.{ "diff", "--quiet", "HEAD" });
    }

    try testgit.fixtureHook(gpa, io, target.dir, ".git/hooks/pre-receive", "status", "0");
    try expect.failure(error.RemoteHooksNotRun, push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main:refs/heads/third"} }));
}

test "a repository on this machine is served under the person's own configuration, as git's receive-pack and upload-pack read it, and not under a command's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testremote.historyRepo(gpa, io, 3);
    defer target.deinit();
    try target.exec(io, &.{ "branch", "gone" });
    try target.exec(io, &.{ "branch", "hidden" });
    try target.exec(io, &.{ "checkout", "-q", "--detach" });
    const target_path = try testremote.absolutePath(gpa, io, target.dir);
    defer gpa.free(target_path);

    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try testremote.absolutePath(gpa, io, home.dir);
    defer gpa.free(home_path);
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[receive]\n\tdenyDeletes = true\n[transfer]\n\thideRefs = refs/heads/hidden\n" });
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    here.report_failures = false;
    try here.addRemote(io, "origin", target_path);

    var env = try testgit.isolatedEnviron(gpa, home_path);
    defer env.deinit();
    here.environ = &env;
    defer here.environ = null;
    // git: refused under the file's setting, and fetched without the ref.
    try expect.failure(error.GitFailed, here.exec(io, &.{ "push", "-q", "origin", ":gone" }));
    const listed = try here.run(io, &.{ "ls-remote", "origin", "refs/heads/hidden" });
    defer gpa.free(listed);
    try testing.expectEqualStrings("", listed);

    var repo = try Repository.open(gpa, io, here.dir, .{ .user_config = .{
        .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" },
        .home = home_path,
    } });
    defer repo.deinit(io);
    var refused = try push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{":refs/heads/gone"} });
    defer refused.deinit();
    try expect.equal(RefResult.Status.rejected_by_remote, refused.refs[0].status);
    try testing.expectEqualStrings("deletion prohibited", refused.refs[0].message.?);
    var session = try transport.Session.open(gpa, io, target_path, .{ .service = .upload_pack, .kind = null }, .{ .means = .none, .config = repo.configuration() });
    defer session.deinit(io);
    var refs = try session.listRefs(gpa, io, &.{});
    defer refs.deinit();
    for (refs.refs) |ref| try testing.expect(!std.mem.eql(u8, ref.name, "refs/heads/hidden"));

    // Given for the command alone, neither carries it across.
    here.environ = null;
    try here.exec(io, &.{ "-c", "receive.denyDeletes=true", "push", "-q", "origin", ":gone" });
    try target.exec(io, &.{ "branch", "gone" });
    var commanded = try Repository.open(gpa, io, here.dir, .{ .user_config = .{ .command = &.{"receive.denyDeletes=true"} } });
    defer commanded.deinit(io);
    var deleted = try push(gpa, io, &commanded, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{":refs/heads/gone"} });
    defer deleted.deinit();
    try expect.equal(RefResult.Status.ok, deleted.refs[0].status);
}

test "updateInstead writes a linked working tree under the person's configuration, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{});
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    try root.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[core]\n\tautocrlf = true\n" });
    var env = try testgit.isolatedEnviron(gpa, root_path);
    defer env.deinit();
    var written: [2][]u8 = undefined;
    var n: usize = 0;
    defer for (written[0..n]) |text| gpa.free(text);
    for ([_][]const u8{ "theirs", "ours" }) |name| {
        var target = try testremote.historyRepo(gpa, io, 3);
        defer target.deinit();
        try target.setConfig(io, "receive.denyCurrentBranch", "updateInstead");
        const linked = try gpa.print("{s}/{s}", .{ root_path, name });
        defer gpa.free(linked);
        try target.exec(io, &.{ "worktree", "add", "-q", linked, "side" });
        const target_path = try testremote.absolutePath(gpa, io, target.dir);
        defer gpa.free(target_path);
        var here = try testgit.Repo.init(gpa, io, &.{});
        defer here.deinit();
        try here.addRemote(io, "origin", target_path);
        try here.exec(io, &.{ "fetch", "-q", "origin" });
        if (std.mem.eql(u8, name, "theirs")) {
            here.environ = &env;
            defer here.environ = null;
            try here.exec(io, &.{ "push", "-q", "origin", "origin/main:refs/heads/side" });
        } else {
            var repo = try Repository.open(gpa, io, here.dir, .{ .user_config = .{
                .global = .{ .dir = .of(root.dir), .sub_path = ".gitconfig" },
                .home = root_path,
            } });
            defer repo.deinit(io);
            var outcome = try push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"origin/main:refs/heads/side"} });
            defer outcome.deinit();
            try expect.equal(RefResult.Status.ok, outcome.refs[0].status);
        }
        var dir = try root.dir.openDir(io, name, .{});
        defer dir.close(io);
        written[n] = try dir.readFileAlloc(io, "src/a.txt", gpa, .unlimited);
        n += 1;
    }
    try testing.expectEqualStrings(written[0], written[1]);
    try testing.expect(std.mem.find(u8, written[1], "change 2\r\n") != null);
}

test "a push with no permission to run programs is refused wherever the remote's hooks are: a relative core.hooksPath, or one the configuration declares" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testremote.historyRepo(gpa, io, 2);
    defer target.deinit();
    const target_path = try testremote.absolutePath(gpa, io, target.dir);
    defer gpa.free(target_path);
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    here.report_failures = false;
    try here.addRemote(io, "origin", target_path);
    try here.exec(io, &.{ "fetch", "-q", "origin" });
    try here.exec(io, &.{ "checkout", "-q", "-b", "main", "origin/main" });
    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);

    // Taken from the git directory, where the receive hooks run.
    try testgit.fixtureHook(gpa, io, target.dir, ".git/kept-hooks/pre-receive", "status", "1");
    for ([_][]const [2][]const u8{
        &.{.{ "core.hooksPath", "kept-hooks" }},
        &.{ .{ "hook.policy.event", "pre-receive" }, .{ "hook.policy.command", "false" } },
    }, 0..) |settings, n| {
        for (settings) |setting| try target.setConfig(io, setting[0], setting[1]);
        var name_buf: [32]u8 = undefined;
        const refspec = try std.mem.print(&name_buf, "main:refs/heads/new-{d}", .{n});
        try expect.failure(error.GitFailed, here.exec(io, &.{ "push", "-q", "origin", refspec }));
        try expect.failure(error.RemoteHooksNotRun, push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{refspec} }));
        try target.exec(io, &.{ "config", "--unset", settings[0][0] });
    }
    const refs = try target.run(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer gpa.free(refs);
    try testing.expect(std.mem.find(u8, refs, "new-") == null);
}

test "a repository on this machine refuses a ref of one level under refs/ as receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testremote.historyRepo(gpa, io, 2);
    defer target.deinit();
    try target.setConfig(io, "receive.denyCurrentBranch", "ignore");
    const target_path = try testremote.absolutePath(gpa, io, target.dir);
    defer gpa.free(target_path);

    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    try here.addRemote(io, "origin", target_path);
    try here.exec(io, &.{ "fetch", "-q", "origin" });
    try here.exec(io, &.{ "checkout", "-q", "-b", "main", "origin/main" });

    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    var outcome = try push(gpa, io, &repo, "origin", .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{ "main:refs/funny", "main:refs/heads/fine" } });
    defer outcome.deinit();
    // receive-pack checks the name after `refs/` as a full ref name, which
    // `funny` alone is not.
    try expect.equal(RefResult.Status.rejected_by_remote, outcome.refs[0].status);
    try testing.expectEqualStrings("funny refname", outcome.refs[0].message.?);
    try expect.equal(RefResult.Status.ok, outcome.refs[1].status);
    target.report_failures = false;
    try expect.failure(error.GitFailed, target.exec(io, &.{ "rev-parse", "--verify", "-q", "refs/funny" }));
    // git refuses the same.
    here.report_failures = false;
    try expect.failure(error.GitFailed, here.exec(io, &.{ "push", "-q", "origin", "main:refs/funny2" }));
}

test "a remote with two push URLs is pushed to both, as git pushes to both" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = try PushTwins.init(gpa, io);
    defer twins.deinit();
    for ([_][]const u8{ "git", "relic" }) |who| {
        const first = try gpa.print("{s}/remote-{s}.git", .{ twins.root_path, who });
        defer gpa.free(first);
        const second = try gpa.print("{s}/extra-{s}.git", .{ twins.root_path, who });
        defer gpa.free(second);
        try twins.git(twins.root.borrow().dir, &.{ "clone", "-q", "--bare", first, second });
        const work_name = try gpa.print("work-{s}", .{who});
        defer gpa.free(work_name);
        var work = try twins.root.borrow().dir.openDir(io, work_name, .{});
        defer work.close(io);
        try twins.git(work, &.{ "config", "--add", "remote.origin.pushurl", first });
        try twins.git(work, &.{ "config", "--add", "remote.origin.pushurl", second });
    }
    var outcome = try twins.pushBoth(&.{ "origin", "main" }, .{ .means = .none, .hooks = null, .who = test_who, .refspecs = &.{"main"} });
    defer outcome.deinit();
    try expect.equal(@as(usize, 2), outcome.refs.len);
    try testing.expect(!std.mem.eql(u8, outcome.refs[0].url, outcome.refs[1].url));
    var extra_git = try twins.root.borrow().dir.openDir(io, "extra-git.git", .{});
    defer extra_git.close(io);
    var extra_relic = try twins.root.borrow().dir.openDir(io, "extra-relic.git", .{});
    defer extra_relic.close(io);
    const theirs = try twins.gitOut(extra_git, &.{ "rev-parse", "main" });
    defer gpa.free(theirs);
    const ours = try twins.gitOut(extra_relic, &.{ "rev-parse", "main" });
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
}

test "a peel that fails to read returns the failure, at every call of a push" {
    try testremote.everyPeelFails(std.testing.allocator, std.testing.io, commitOf);
}
