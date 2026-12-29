//! A repository's hooks, found and run the way git finds and runs them.
//!
//! A hook is a program a person put in the repository, so running one is the
//! caller's decision: an operation that could run a hook takes a
//! `?*Runner`, most of them in `repo.Grants.hooks`, and `null` runs none.
//! A `Runner` carries the permission (`program.Programs`), where
//! the hooks are looked for, and where they run.
//!
//! git looks in `core.hooksPath` when it is set and in the shared `hooks/`
//! directory otherwise, so every linked worktree runs the same hooks. A file
//! there runs only if it is executable; one that is not is passed over, and
//! `Ran.passed_over` says so where git prints its advice. A hook runs with
//! the top of the working tree as its directory — the git directory in a
//! bare repository — directly, or by `sh` where it is a script with no `#!`
//! line, with its standard output sent to standard error so that it cannot
//! be mistaken for anything the caller prints. Hooks declared in the
//! configuration, with `hook.<name>.event` and `hook.<name>.command`, run
//! before that file, in the order the configuration last named them, and
//! through the shell, because each is a command line.
//!
//! What a hook starts from is the caller's environment less the variables
//! that point a `git` at a particular repository — `GIT_DIR`,
//! `GIT_INDEX_FILE`, `GIT_WORK_TREE` and the rest of git's own list. The hook
//! runs in this repository, and a `GIT_DIR` inherited from wherever the
//! caller was started would send the hook's own `git` commands somewhere
//! else. What git sets for a particular hook — `GIT_INDEX_FILE` for the
//! commit hooks, `GIT_EDITOR=:` when no editor runs — is set here the same
//! way.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fs = @import("fs/fs.zig");
const disk_names = @import("fs.zig").disk_names;
const hash = @import("hash/hash.zig");
const object = @import("object/object.zig");
const config_mod = @import("config/config.zig");
const program = @import("process.zig").program;
const hook_input = @import("hooks/input.zig");
const LockedAllocator = @import("locked_allocator.zig").LockedAllocator;

const Oid = hash.Oid;

/// Errors from finding and running hooks.
pub const Error = error{
    /// A hook that can stop the operation failed: it exited with a status
    /// other than zero, was killed, or could not be started, all of which
    /// git counts alike. `Runner.failure` names the hook and how it ended.
    HookRejected,
    /// `hook.<name>.event` names a hook that has no `hook.<name>.command`
    /// and is not disabled. git refuses to run any hook for that event;
    /// `Runner.refused` names it.
    HookCommandMissing,
    /// A configured hook's own name is the name of an event, which git
    /// refuses because `hook.<name>.enabled` would then mean two things.
    /// `Runner.refused` names it.
    HookNameIsAnEvent,
} || program.Error;

/// Errors from making a runner.
pub const InitError = Allocator.Error || Io.Dir.RealPathError ||
    error{ MalformedValue, NameTooLong } || config_mod.PathSettingError;

/// Where a hook's output goes.
pub const Output = enum {
    /// To this process's standard error, as git sends it — or, for
    /// `pre-push`, its standard output to this process's standard output.
    inherit,
    /// Into `Runner.captured`, standard output and standard error as one
    /// stream in the order the hook wrote them, as git's hooks reach the
    /// person, for a caller that shows it somewhere of its own.
    capture,
    /// Nowhere.
    ignore,
};

/// How a runner behaves.
pub const Options = struct {
    output: Output = .inherit,
    /// `GIT_PREFIX`: the subdirectory of the working tree the person is
    /// working in, `/`-terminated, or empty at the top. git sets it for
    /// every program it starts.
    prefix: []const u8 = "",
    /// Who does the work of the hooks `git lfs install` writes. A hook
    /// file that is exactly one of git-lfs's own — `isGitLfsHook` — is not
    /// started when this is set; this is called in its place, so a
    /// repository set up by git-lfs works on a machine without git-lfs,
    /// where the hook itself would stop with "git-lfs was not found".
    /// `lfshooks.Native` is relic's own.
    lfs: ?*LfsHooks = null,
};

/// What stands in for git-lfs's own hooks: a node its owner embeds, found
/// again from the node by `@fieldParentPtr`.
pub const LfsHooks = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// Do what `git lfs <event>` would do with what the hook is handed.
        /// Returning false fails the hook, as the hook's own exit would; a
        /// cancel is returned.
        run: *const fn (lfs: *LfsHooks, io: Io, event: []const u8, handed: Handed) Io.Cancelable!bool,
    };

    /// What the hook would be handed.
    pub const Handed = struct {
        args: []const []const u8,
        input: []const u8,
        /// The environment the hook would start from: `Runner.programs`'s.
        environ: *const std.process.Environ.Map,
    };

    pub fn run(lfs: *LfsHooks, io: Io, event: []const u8, handed: Handed) Io.Cancelable!bool {
        return lfs.vtable.run(lfs, io, event, handed);
    }
};

/// The hook `git lfs install` writes for `{{Command}}`, and the ones older
/// releases wrote, which git-lfs itself still recognises as its own.
const git_lfs_hook_current = "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { printf >&2 \"\\n%s\\n\\n\" \"This repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting the '{{Command}}' file in the hooks directory (set by 'core.hookspath'; usually '.git/hooks').\"; exit 2; }\ngit lfs {{Command}} \"$@\"";
const git_lfs_hook_older = [_][]const u8{
    "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { echo >&2 \"\\nThis repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting the '{{Command}}' file in the hooks directory (set by 'core.hookspath'; usually '.git/hooks').\\n\"; exit 2; }\ngit lfs {{Command}} \"$@\"",
    "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { echo >&2 \"\\nThis repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting '.git/hooks/{{Command}}'.\\n\"; exit 2; }\ngit lfs {{Command}} \"$@\"",
    "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { echo >&2 \"\\nThis repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting .git/hooks/{{Command}}.\\n\"; exit 2; }\ngit lfs {{Command}} \"$@\"",
};
/// The pre-push hooks git-lfs wrote before it wrote the others.
const git_lfs_pre_push_oldest = [_][]const u8{
    "#!/bin/sh\ngit lfs push --stdin $*",
    "#!/bin/sh\ngit lfs push --stdin \"$@\"",
    "#!/bin/sh\ngit lfs pre-push \"$@\"",
    "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { echo >&2 \"\\nThis repository has been set up with Git LFS but Git LFS is not installed.\\n\"; exit 0; }\ngit lfs pre-push \"$@\"",
    "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { echo >&2 \"\\nThis repository has been set up with Git LFS but Git LFS is not installed.\\n\"; exit 2; }\ngit lfs pre-push \"$@\"",
};

/// The events git-lfs writes a hook for.
pub const git_lfs_events = [_][]const u8{ "pre-push", "post-checkout", "post-commit", "post-merge" };

/// Whether `contents` is a hook git-lfs wrote for `event`, in this release
/// or an earlier one, compared as git-lfs compares it: white space at the
/// start of each line and at either end ignored.
pub fn isGitLfsHook(event: []const u8, contents: []const u8) bool {
    for (git_lfs_events) |e| {
        if (std.mem.eql(u8, e, event)) break;
    } else return false;
    var buf: [1024]u8 = undefined;
    const normal = undent(&buf, contents) orelse return false;
    if (matchesTemplate(normal, git_lfs_hook_current, event)) return true;
    for (git_lfs_hook_older) |t| {
        if (matchesTemplate(normal, t, event)) return true;
    }
    if (std.mem.eql(u8, event, "pre-push")) {
        for (git_lfs_pre_push_oldest) |t| {
            if (std.mem.eql(u8, normal, t)) return true;
        }
    }
    return false;
}

/// `contents` with every line's leading blanks taken off and the whole
/// trimmed, into `buf`; `null` for a file longer than git-lfs reads.
fn undent(buf: *[1024]u8, contents: []const u8) ?[]const u8 {
    if (contents.len > buf.len) return null;
    var len: usize = 0;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) {
            buf[len] = '\n';
            len += 1;
        }
        first = false;
        const kept = std.mem.trimStart(u8, line, " \t");
        @memcpy(buf[len..][0..kept.len], kept);
        len += kept.len;
    }
    return std.mem.trim(u8, buf[0..len], " \t\r\n");
}

/// Whether `text` is `template` with each `{{Command}}` as `event`.
fn matchesTemplate(text: []const u8, template: []const u8, event: []const u8) bool {
    var rest = text;
    var parts = std.mem.splitSequence(u8, template, "{{Command}}");
    var first = true;
    while (parts.next()) |part| {
        if (!first) {
            if (!std.mem.startsWith(u8, rest, event)) return false;
            rest = rest[event.len..];
        }
        first = false;
        if (!std.mem.startsWith(u8, rest, part)) return false;
        rest = rest[part.len..];
    }
    return rest.len == 0;
}

/// What a runner needs to know about the repository.
pub const Place = struct {
    config: *const config_mod.Config,
    /// The per-worktree directory, which the repository keeps open.
    git_dir: aegis.own.Unowned(Io.Dir),
    /// The shared directory, where `hooks/` lives.
    common_dir: aegis.own.Unowned(Io.Dir),
    /// The working tree, or `null` in a bare repository.
    work_dir: ?aegis.own.Unowned(Io.Dir),
};

/// Where a repository's hooks are, and which ones its configuration
/// declares: the one reading of both, for a runner and for `anyOf`.
const Found = struct {
    /// `Runner.dir`.
    dir: []const u8,
    /// `Runner.cwd`.
    cwd: []const u8,
    configured: []const Configured,
    disabled_events: []const []const u8,
    event_jobs: []const EventJobs,

    /// What it holds is `arena`'s.
    fn read(arena: Allocator, io: Io, place: Place) Self.InitError!Found {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const top = (place.work_dir orelse place.git_dir).get();
        const cwd = try arena.dupe(u8, try fs.realPath(io, top, &buf));

        // Read as git's configset reads it: the last value alone.
        const hooks_path = if (place.config.find("core.hookspath")) |entry|
            try config_mod.pathSetting(arena, io, top, place.config.sources.home, entry.value)
        else
            null;
        const dir: []const u8 = if (hooks_path) |configured|
            // A relative `core.hooksPath` is taken from where the hooks run.
            // An empty one stands for no directory, as in git, which then
            // looks for `/<event>`: never the working tree, whose files are
            // whoever's wrote them.
            if (configured.len == 0 or std.Io.Dir.path.isAbsolute(configured))
                configured
            else
                try std.mem.concat(arena, u8, &.{ cwd, "/", configured })
        else blk: {
            const common = try fs.realPath(io, place.common_dir.get(), &buf);
            break :blk try std.mem.concat(arena, u8, &.{ common, "/hooks" });
        };

        var disabled_events: std.ArrayList([]const u8) = .empty;
        var event_jobs: std.ArrayList(EventJobs) = .empty;
        const configured = try readConfigured(arena, place.config, &disabled_events, &event_jobs);
        return .{
            .dir = dir,
            .cwd = cwd,
            .configured = configured,
            .disabled_events = disabled_events.items,
            .event_jobs = event_jobs.items,
        };
    }
};

/// The first of `names` that a hook of the repository at `place` would run
/// for, a file or one the configuration declares, or `null`: what is asked
/// of a repository whose hooks the caller gave no permission to run, before
/// anything they might have refused. A `Runner` there finds the same ones.
pub fn anyOf(gpa: Allocator, io: Io, place: Place, names: []const []const u8) Self.InitError!?[]const u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const found: Found = try .read(arena_instance.allocator(), io, place);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (names) |name| {
        if (declared(found.configured, found.disabled_events, name)) return name;
        if (try findFile(found.dir, io, name, &path_buf) == .found) return name;
    }
    return null;
}

/// Whether a configured hook would run for `event`.
fn declared(configured: []const Configured, disabled_events: []const []const u8, event: []const u8) bool {
    for (disabled_events) |name| if (std.mem.eql(u8, name, event)) return false;
    for (configured) |hook| if (std.mem.eql(u8, hook.event, event) and !hook.disabled) return true;
    return false;
}

const Lookup = union(enum) { missing, not_executable, found: []const u8 };

/// The file in the hooks' directory `dir` that git would run for `event`,
/// its path in `buf`.
fn findFile(dir: []const u8, io: Io, event: []const u8, buf: []u8) (error{NameTooLong} || Io.Cancelable)!Lookup {
    const path = std.mem.print(buf, "{s}/{s}", .{ dir, event }) catch return error.NameTooLong;
    if (builtin.target.os.tag == .windows) {
        // Windows has no executable bit. git for Windows runs a file whose
        // name ends in `.exe` or whose first two bytes are `#!`, and tries
        // `<name>.exe` when `<name>` is not one of those.
        if (try runsOnWindows(io, path)) return .{ .found = path };
        const exe = std.mem.print(buf, "{s}/{s}.exe", .{ dir, event }) catch return error.NameTooLong;
        disk_names.access(io, .cwd(), exe) catch |err| return if (err == error.Canceled) error.Canceled else .missing;
        return .{ .found = exe };
    }
    Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {
            Io.Dir.accessAbsolute(io, path, .{}) catch |e| return if (e == error.Canceled) error.Canceled else .missing;
            return .not_executable;
        },
        error.Canceled => return error.Canceled,
        else => return .missing,
    };
    return .{ .found = path };
}

/// How a hook that failed ended.
pub const Failure = struct {
    event_buf: [64]u8 = undefined,
    event_len: u8 = 0,
    /// `null` when it could not be started.
    term: ?program.Term = null,

    /// The event whose hook failed.
    pub fn event(f: *const Failure) []const u8 {
        return f.event_buf[0..f.event_len];
    }

    /// The exit status, or `null` when it was killed or never started.
    pub fn status(f: *const Failure) ?u32 {
        const term = f.term orelse return null;
        return switch (term) {
            .exited => |code| code,
            else => null,
        };
    }

    fn init(name: []const u8, term: ?program.Term) Failure {
        var f: Failure = .{ .term = term };
        f.event_len = @intCast(@min(name.len, f.event_buf.len));
        @memcpy(f.event_buf[0..f.event_len], name[0..f.event_len]);
        return f;
    }
};

/// What running one event's hooks did.
pub const Ran = struct {
    /// How many hooks ran. Zero when the event has none.
    count: u32 = 0,
    /// The first one that failed, or `null`.
    failure: ?Failure = null,
    /// A file named for the event is in the hooks directory and is not
    /// executable, so it did not run. git prints advice when this happens;
    /// here it is a value for the caller to show.
    passed_over: bool = false,
    /// The file was git-lfs's own hook, and `Options.lfs` did its work in
    /// its place.
    lfs_native: bool = false,

    /// Whether every hook that ran succeeded.
    pub fn succeeded(r: Ran) bool {
        return r.failure == null;
    }
};

/// Every event git runs a hook for, from githooks(5). A configured hook may
/// not be named after one.
pub const events = [_][]const u8{
    "applypatch-msg",        "pre-applypatch",     "post-applypatch",
    "pre-commit",            "pre-merge-commit",   "prepare-commit-msg",
    "commit-msg",            "post-commit",        "pre-rebase",
    "post-checkout",         "post-merge",         "pre-push",
    "pre-receive",           "update",             "proc-receive",
    "post-receive",          "post-update",        "reference-transaction",
    "push-to-checkout",      "pre-auto-gc",        "post-rewrite",
    "sendemail-validate",    "fsmonitor-watchman", "p4-changelist",
    "p4-prepare-changelist", "p4-post-changelist", "p4-pre-submit",
    "post-index-change",
};

/// One hook the configuration declares for an event.
pub const Configured = struct {
    /// The hook's own name, the `<name>` of `hook.<name>.command`.
    name: []const u8,
    event: []const u8,
    /// The command line, or `null` when none is set.
    command: ?[]const u8,
    /// `hook.<name>.enabled = false`.
    disabled: bool,
    /// `hook.<name>.parallel = true`: it may run beside the event's other
    /// hooks. One that may not keeps the event's hooks to one at a time.
    parallel: bool = false,
};

/// `hook.<event>.jobs`: how many of an event's hooks run at once.
pub const EventJobs = struct { event: []const u8, jobs: u32 };

/// Permission to run a repository's hooks, and where they are.
///
/// A runner is one task's: `failure` and `captured` record what the last
/// call did.
pub const Runner = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    programs: program.Programs,
    options: Options,
    /// The directory traditional hooks are looked for in, absolute.
    dir: []const u8,
    /// The directory a hook runs in, absolute.
    cwd: []const u8,
    /// Every configured hook, in the order git runs them for their event.
    configured: []const Configured,
    /// Events whose configured hooks `hook.<event>.enabled = false` turns
    /// off. A hook file for the event still runs, as it does in git.
    disabled_events: []const []const u8,
    /// `hook.jobs`: how many of an event's hooks run at once, one unless
    /// set (`-1`, as many as there are processors).
    jobs: u32 = 1,
    /// `hook.<event>.jobs`, which an event's own count overrides
    /// `hook.jobs` with.
    event_jobs: []const EventJobs = &.{},
    arena: std.heap.ArenaAllocator.State,
    /// What stopped the last operation `error.HookRejected` ended.
    failure: Failure = .{},
    /// The configured hook `error.HookCommandMissing` or
    /// `error.HookNameIsAnEvent` is about.
    refused: []const u8 = "",
    /// What the hooks printed, when `Options.output` is `.capture`. The
    /// caller may clear it between calls.
    captured: std.ArrayList(u8) = .empty,

    /// Find where the repository's hooks are and read which ones the
    /// configuration declares.
    pub fn init(
        gpa: Allocator,
        io: Io,
        place: Place,
        programs: program.Programs,
        options: Options,
    ) Self.InitError!Runner {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const found: Found = try .read(arena_instance.allocator(), io, place);
        return .{
            .gpa = gpa,
            .programs = programs,
            .options = options,
            .dir = found.dir,
            .cwd = found.cwd,
            .configured = found.configured,
            .disabled_events = found.disabled_events,
            .jobs = jobsOf(place.config.get("hook.jobs")) orelse 1,
            .event_jobs = found.event_jobs,
            .arena = arena_instance.state,
        };
    }

    /// Release the runner.
    pub fn deinit(runner: *Runner) void {
        runner.captured.deinit(runner.gpa);
        var arena = runner.arena.promote(runner.gpa);
        arena.deinit();
        runner.* = undefined;
    }

    /// What one event's hooks are handed.
    pub const Request = struct {
        args: []const []const u8 = &.{},
        /// Every hook for the event reads the same bytes on its standard
        /// input. Empty is an empty input, which is what a hook given none
        /// reads.
        input: []const u8 = "",
        /// Set on top of the environment, after git's own list is cleared.
        set: []const program.Var = &.{},
        /// Whether standard output goes where standard error goes. Every
        /// hook's does except `pre-push`'s; with more than one at once, as in
        /// git, `pre-push`'s too.
        stdout_to_stderr: bool = true,
        /// How many of the event's hooks run at once, over what the
        /// configuration says: git's `run_hooks_opt.jobs`, which `1` keeps
        /// to one at a time, as git keeps the hooks that may write one file
        /// or the index between them: `applypatch-msg`, `pre-commit`,
        /// `pre-merge-commit`, `prepare-commit-msg`, `commit-msg`,
        /// `post-commit`, `post-checkout` and `push-to-checkout`.
        jobs: ?u32 = null,
    };

    /// Run every hook for `event`, in git's order: the configured ones,
    /// then the file. Each one runs whatever the one before it did, as in
    /// git; the result says whether any failed, and the typed calls below
    /// decide what a failure means.
    pub fn run(runner: *Runner, io: Io, event: []const u8, request: Request) Self.Error!Ran {
        if (misnamed(runner.configured)) |name| {
            runner.refused = name;
            return error.HookNameIsAnEvent;
        }
        var ran: Ran = .{};
        const event_disabled = for (runner.disabled_events) |name| {
            if (std.mem.eql(u8, name, event)) break true;
        } else false;

        // The event's hooks in git's order -- the configured ones, then the
        // file -- and how many may run at once, as git's `get_hook_jobs`
        // decides it.
        var planned: std.ArrayList(Planned) = .empty;
        defer planned.deinit(runner.gpa);
        var jobs = request.jobs orelse runner.jobsFor(event);
        for (runner.configured) |hook| {
            if (!std.mem.eql(u8, hook.event, event)) continue;
            if (hook.disabled or event_disabled) continue;
            const command = hook.command orelse {
                runner.refused = hook.name;
                return error.HookCommandMissing;
            };
            if (request.jobs == null and !hook.parallel) jobs = 1;
            try planned.append(runner.gpa, .{ .command = command, .shell = true });
        }

        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var lfs_native = false;
        switch (try findFile(runner.dir, io, event, &path_buf)) {
            .missing => {},
            .not_executable => ran.passed_over = true,
            .found => |path| {
                if (runner.options.lfs != null and try gitLfsHookFile(io, event, path)) {
                    lfs_native = true;
                } else try planned.append(runner.gpa, .{ .command = path, .shell = false });
            },
        }

        if (jobs > 1 and planned.items.len > 1) {
            try runner.runAtOnce(io, event, &ran, request, planned.items, jobs);
        } else for (planned.items) |p| try runner.runOne(io, event, &ran, request, p.command, p.shell);

        if (lfs_native) {
            const lfs_hooks = runner.options.lfs.?;
            ran.count += 1;
            ran.lfs_native = true;
            if (!try lfs_hooks.run(io, event, .{ .args = request.args, .input = request.input, .environ = runner.programs.environ }) and ran.failure == null) {
                ran.failure = .init(event, .{ .exited = 1 });
            }
        }
        return ran;
    }

    /// One hook to run: its command line, or its file.
    const Planned = struct { command: []const u8, shell: bool };

    /// `hook.<event>.jobs`, else `hook.jobs`.
    fn jobsFor(runner: *const Runner, event: []const u8) u32 {
        for (runner.event_jobs) |e| if (std.mem.eql(u8, e.event, event)) return e.jobs;
        return runner.jobs;
    }

    /// git's `run_processes_parallel` for an event's hooks: `jobs` of them
    /// at once, each one's standard output and error kept as one stream
    /// and given out whole in the order they started, so that none
    /// interleaves another; a failure the first, in that order, that
    /// failed. An `Io` with no concurrency runs them one after another.
    fn runAtOnce(runner: *Runner, io: Io, event: []const u8, ran: *Ran, request: Request, planned: []const Planned, jobs: u32) ErrorNamespace.Error!void {
        const gpa = runner.gpa;
        const results = try gpa.alloc(AtOnce, planned.len);
        defer {
            for (results) |*r| if (r.outcome) |*o| o.deinit(gpa);
            gpa.free(results);
        }
        @memset(results, .{});
        var merged = request;
        merged.stdout_to_stderr = true;
        // The runner's allocator need not be thread-safe, and the tasks
        // start, read and keep what each hook said with it.
        var locked: LockedAllocator = .{ .child = .init(gpa), .io = io };
        var work: AtOnceWork = .{ .runner = runner, .gpa = locked.allocator(), .io = io, .request = merged, .planned = planned, .results = results };
        var group: Io.Group = .init;
        var spawned: usize = 1;
        var available = true;
        while (available and spawned < @min(jobs, planned.len)) : (spawned += 1) {
            // An `Io` with no more concurrency to give starts no more
            // workers: this task runs whatever the started ones leave.
            available = if (group.concurrent(io, AtOnceWork.run, .{&work})) |_| true else |err| switch (err) {
                error.ConcurrencyUnavailable => false,
            };
        }
        work.run();
        // A hook this task ran met a cancel: the others are canceled too,
        // and none is started after it.
        if (work.canceled.load(.monotonic) == .canceled) {
            group.cancel(io);
            return error.Canceled;
        }
        group.await(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
        };
        var stderr_buf: [4096]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
        const said: aegis.io.WriteEnd = .fromFile(&stderr);
        for (results) |*r| {
            if (r.err) |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (!cannotStart(err)) return err;
                ran.count += 1;
                if (ran.failure == null) ran.failure = .init(event, null);
                continue;
            }
            const outcome = &(r.outcome orelse continue);
            ran.count += 1;
            switch (runner.options.output) {
                .capture => try runner.captured.appendSlice(gpa, outcome.stdout),
                .inherit => said.writer().writeAll(outcome.stdout) catch |err| try canceledOr(said, err),
                .ignore => {},
            }
            if (!outcome.succeeded() and ran.failure == null) ran.failure = .init(event, outcome.term);
        }
        said.writer().flush() catch |err| try canceledOr(said, err);
    }

    /// A write to this process's standard error that failed: a cancel that
    /// stopped it is returned; any other failure only loses the output.
    fn canceledOr(said: aegis.io.WriteEnd, failed: error{WriteFailed}) Io.Cancelable!void {
        if (said.settle(failed) == error.Canceled) return error.Canceled;
    }

    const AtOnce = struct { outcome: ?program.Outcome = null, err: ?program.Error = null };

    /// What the tasks of `runAtOnce` share: each takes the next hook.
    const AtOnceWork = struct {
        runner: *const Runner,
        gpa: Allocator,
        io: Io,
        request: Request,
        planned: []const Planned,
        results: []AtOnce,
        /// How many hooks the tasks have claimed: each takes the next by
        /// its index until none is left.
        next: Claimed = Claimed.init(Claims.fromRaw(0)),
        /// Whether a hook met a cancel: no task claims another after it.
        canceled: aegis.Atomic(Cancel) = aegis.Atomic(Cancel).init(.running),

        const Claims = aegis.units.Count(Planned, usize);
        const Claimed = aegis.Atomic(Claims);
        const Cancel = enum(u8) { running, canceled };

        fn run(w: *AtOnceWork) void {
            while (w.canceled.load(.monotonic) == .running) {
                const claim = w.next.fetchAddWrapping(Claims.fromRaw(1), .monotonic);
                if (claim.compare(.fromRaw(w.planned.len)) != .lt) return;
                const at = claim.raw();
                w.results[at] = w.runCaptured(w.planned[at]) catch |err| .{ .err = err };
                if (w.results[at].err) |err| if (err == error.Canceled) w.canceled.store(.canceled, .monotonic);
            }
        }

        fn runCaptured(w: *AtOnceWork, p: Planned) program.Error!AtOnce {
            const gpa = w.gpa;
            var prepared: Prepared = .{};
            defer prepared.deinit(gpa);
            const invocation = try w.runner.prepare(gpa, &prepared, w.request, p.command, p.shell, .capture);
            return .{ .outcome = try program.run(gpa, w.io, w.runner.programs, invocation, .{ .input = w.request.input }) };
        }
    };

    /// Whether any hook would run for `event`.
    pub fn exists(runner: *Runner, io: Io, event: []const u8) bool {
        if (declared(runner.configured, runner.disabled_events, event)) return true;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        // A cancel, which this has no error to return, is put back for the
        // caller's next cancelation point.
        return switch (findFile(runner.dir, io, event, &path_buf) catch |err| {
            if (err == error.Canceled) io.recancel();
            return false;
        }) {
            .found => true,
            else => false,
        };
    }

    /// Start `event`'s hook file for a conversation over its standard input
    /// and output, as git starts `proc-receive`: the file alone, never a
    /// configured hook, with its standard error a third pipe for the caller
    /// to drain beside the conversation. `null` when there is no such file
    /// to run. Where the caller cannot drain it, its standard error is
    /// this process's own.
    pub fn start(runner: *Runner, io: Io, event: []const u8, request: Request, stderr: StartStderr) Self.Error!?program.Running {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = switch (try findFile(runner.dir, io, event, &path_buf)) {
            .found => |path| path,
            .missing, .not_executable => return null,
        };
        var prepared: Prepared = .{};
        defer prepared.deinit(runner.gpa);
        var invocation = try runner.prepare(runner.gpa, &prepared, request, path, false, runner.options.output);
        invocation.stdout = .capture;
        invocation.stderr = switch (stderr) {
            .pipe => .capture,
            .inherit => .inherit,
        };
        return try program.start(runner.gpa, io, runner.programs, invocation);
    }

    /// Where a started hook's standard error goes.
    pub const StartStderr = enum { pipe, inherit };

    /// A hook's command line and the variables set for it.
    const Prepared = struct {
        argv: std.ArrayList([]const u8) = .empty,
        set: std.ArrayList(program.Var) = .empty,

        fn deinit(prepared: *Prepared, gpa: Allocator) void {
            prepared.argv.deinit(gpa);
            prepared.set.deinit(gpa);
        }
    };

    /// How `command` runs for `request`: in the hooks' directory, with
    /// `GIT_PREFIX` and git's repository variables cleared, its output
    /// where `Options.output` sends it.
    fn prepare(runner: *const Runner, gpa: Allocator, prepared: *Prepared, request: Request, command: []const u8, shell: bool, output: Output) Allocator.Error!program.Invocation {
        try prepared.argv.append(gpa, command);
        try prepared.argv.appendSlice(gpa, request.args);
        try prepared.set.append(gpa, .{ .name = "GIT_PREFIX", .value = runner.options.prefix });
        try prepared.set.appendSlice(gpa, request.set);
        return .{
            .argv = prepared.argv.items,
            .shell = shell,
            .cwd = .{ .path = runner.cwd },
            .set = prepared.set.items,
            .unset = &program.repository_variables,
            .stderr = switch (output) {
                .inherit => .inherit,
                .capture => .to_stdout,
                .ignore => .ignore,
            },
            .stdout = switch (output) {
                .inherit => if (request.stdout_to_stderr) .to_stderr else .inherit,
                .capture => .capture,
                .ignore => .ignore,
            },
        };
    }

    fn runOne(
        runner: *Runner,
        io: Io,
        event: []const u8,
        ran: *Ran,
        request: Request,
        command: []const u8,
        shell: bool,
    ) ErrorNamespace.Error!void {
        const gpa = runner.gpa;
        var prepared: Prepared = .{};
        defer prepared.deinit(gpa);
        const capture = runner.options.output == .capture;
        var outcome = program.run(gpa, io, runner.programs, try runner.prepare(gpa, &prepared, request, command, shell, runner.options.output), .{
            .input = request.input,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // A hook that cannot be started has failed, which is how git
            // counts it too.
            if (cannotStart(err)) {
                ran.count += 1;
                if (ran.failure == null) ran.failure = .init(event, null);
                return;
            }
            return err;
        };
        defer outcome.deinit(gpa);
        ran.count += 1;
        if (capture) {
            // Standard error came on standard output's pipe.
            try runner.captured.appendSlice(gpa, outcome.stdout);
        }
        if (!outcome.succeeded() and ran.failure == null) ran.failure = .init(event, outcome.term);
    }

    /// Run `event`'s hooks as ones that can stop the operation: a failure is
    /// `error.HookRejected`, with `failure` saying which and how.
    pub fn block(runner: *Runner, io: Io, event: []const u8, request: Request) Self.Error!Ran {
        const ran = try runner.run(io, event, request);
        if (ran.failure) |f| {
            runner.failure = f;
            return error.HookRejected;
        }
        return ran;
    }

    /// What the commit hooks are told about the commit being made.
    pub const CommitEnv = struct {
        /// The index being committed, absolute: `GIT_INDEX_FILE`.
        index_path: []const u8,
        /// The author git exports as `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`
        /// and `GIT_AUTHOR_DATE` while it commits, when there is one.
        author: ?object.Signature = null,
        /// Whether the message went through an editor. git then leaves
        /// `GIT_EDITOR` as the hook's environment has it, where otherwise
        /// it sets `:`.
        editor: bool = false,
    };

    fn commitRequest(
        runner: *Runner,
        scratch: *[3][64]u8,
        vars: *[5]program.Var,
        env: CommitEnv,
        args: []const []const u8,
    ) Request {
        _ = runner;
        var n: usize = 0;
        vars[n] = .{ .name = "GIT_INDEX_FILE", .value = env.index_path };
        n += 1;
        // No editor runs here, and git tells the hook so.
        if (!env.editor) {
            vars[n] = .{ .name = "GIT_EDITOR", .value = ":" };
            n += 1;
        }
        if (env.author) |who| {
            const date = formatDate(&scratch[0], who);
            vars[n] = .{ .name = "GIT_AUTHOR_NAME", .value = who.name };
            vars[n + 1] = .{ .name = "GIT_AUTHOR_EMAIL", .value = who.email };
            vars[n + 2] = .{ .name = "GIT_AUTHOR_DATE", .value = date };
            n += 3;
        }
        return .{ .args = args, .set = vars[0..n], .jobs = 1 };
    }

    /// `pre-commit`, before anything is written. It may change the index,
    /// which is why a commit reads the index again after it.
    pub fn preCommit(runner: *Runner, io: Io, env: CommitEnv) Self.Error!Ran {
        var scratch: [3][64]u8 = undefined;
        var vars: [5]program.Var = undefined;
        return runner.block(io, "pre-commit", runner.commitRequest(&scratch, &vars, env, &.{}));
    }

    /// Where a commit's message came from, as `prepare-commit-msg` is told.
    pub const MessageSource = enum {
        message,
        template,
        merge,
        squash,
        commit,

        fn text(s: MessageSource) []const u8 {
            return @tagName(s);
        }
    };

    /// `prepare-commit-msg <file> [<source> [<commit>]]`, which may rewrite
    /// the message file.
    pub const PrepareMessageOptions = struct { source: ?MessageSource = null, commit: ?[]const u8 = null };
    pub fn prepareCommitMsg(runner: *Runner, io: Io, env: CommitEnv, message_path: []const u8, options: PrepareMessageOptions) Self.Error!Ran {
        const source = options.source;
        const commit = options.commit;
        var scratch: [3][64]u8 = undefined;
        var vars: [5]program.Var = undefined;
        var args_buf: [3][]const u8 = undefined;
        var n: usize = 0;
        args_buf[n] = message_path;
        n += 1;
        if (source) |s| {
            args_buf[n] = s.text();
            n += 1;
            if (commit) |c| {
                args_buf[n] = c;
                n += 1;
            }
        }
        return runner.block(io, "prepare-commit-msg", runner.commitRequest(&scratch, &vars, env, args_buf[0..n]));
    }

    /// `commit-msg <file>`, which may rewrite the message file or refuse it.
    pub fn commitMsg(runner: *Runner, io: Io, env: CommitEnv, message_path: []const u8) Self.Error!Ran {
        var scratch: [3][64]u8 = undefined;
        var vars: [5]program.Var = undefined;
        return runner.block(io, "commit-msg", runner.commitRequest(&scratch, &vars, env, &.{message_path}));
    }

    /// `post-commit`, after the branch has moved. It cannot undo anything.
    pub fn postCommit(runner: *Runner, io: Io, env: CommitEnv) Self.Error!Ran {
        var scratch: [3][64]u8 = undefined;
        var vars: [5]program.Var = undefined;
        return runner.run(io, "post-commit", runner.commitRequest(&scratch, &vars, env, &.{}));
    }

    /// What a checkout replaced: `1` for a branch, `0` for paths.
    pub const CheckoutKind = enum { paths, branch };

    /// `post-checkout <old> <new> <flag>`. It cannot undo the checkout; git
    /// makes its status the command's own, which `Ran.failure` carries. One
    /// at a time after every checkout, where git's rebase lets
    /// `hook.jobs` of them run at once.
    pub fn postCheckout(runner: *Runner, io: Io, old: Oid, new: Oid, kind: CheckoutKind) Self.Error!Ran {
        var old_hex: [hash.max_hex_len]u8 = undefined;
        var new_hex: [hash.max_hex_len]u8 = undefined;
        return runner.run(io, "post-checkout", .{ .args = &.{
            old.hex(&old_hex),
            new.hex(&new_hex),
            if (kind == .branch) "1" else "0",
        }, .jobs = 1 });
    }

    /// `post-merge <squash>`, after a merge that succeeded.
    pub const PostMergeOptions = struct { squash: bool = false };

    pub fn postMerge(runner: *Runner, io: Io, options: PostMergeOptions) Self.Error!Ran {
        return runner.run(io, "post-merge", .{ .args = &.{if (options.squash) "1" else "0"} });
    }

    /// `pre-rebase <upstream> [<branch>]`, which may refuse the rebase.
    pub fn preRebase(runner: *Runner, io: Io, upstream: []const u8, branch: ?[]const u8) Self.Error!Ran {
        if (branch) |b| return runner.block(io, "pre-rebase", .{ .args = &.{ upstream, b } });
        return runner.block(io, "pre-rebase", .{ .args = &.{upstream} });
    }

    /// One ref a push is about to update, as `pre-push` reads it.
    pub const PushUpdate = struct {
        /// The local ref being pushed, or `(delete)` for a deletion.
        local_ref: []const u8,
        /// Zero for a deletion.
        local: Oid,
        remote_ref: []const u8,
        /// Zero when the remote ref does not exist yet.
        remote: Oid,
    };

    /// `pre-push <remote> <url>`, with one line per ref on its standard
    /// input: `<local ref> SP <local oid> SP <remote ref> SP <remote oid>
    /// LF`. It may refuse the push. Unlike every other hook, its standard
    /// output is left on standard output.
    pub fn prePush(
        runner: *Runner,
        io: Io,
        remote_name: []const u8,
        url: []const u8,
        updates: []const PushUpdate,
    ) Self.Error!Ran {
        var input: std.Io.Writer.Allocating = .init(runner.gpa);
        defer input.deinit();
        var a: [hash.max_hex_len]u8 = undefined;
        var b: [hash.max_hex_len]u8 = undefined;
        for (updates) |u| {
            input.writer.print("{s} {s} {s} {s}\n", .{ u.local_ref, u.local.hex(&a), u.remote_ref, u.remote.hex(&b) }) catch
                return error.OutOfMemory;
        }
        return runner.block(io, "pre-push", .{
            .args = &.{ remote_name, url },
            .input = input.written(),
            .stdout_to_stderr = false,
        });
    }

    /// Where a ref transaction is when `reference-transaction` runs.
    pub const TransactionState = enum {
        /// Every update is queued and no ref is locked yet.
        preparing,
        /// Every ref is locked and checked.
        prepared,
        /// Every ref has its new value.
        committed,
        /// The transaction was given up.
        aborted,
    };

    /// One ref a transaction changes, as `reference-transaction` reads it.
    pub const RefUpdate = struct {
        /// The value the update expected, or `null` when it expected none or
        /// any: git writes the zero name for both.
        old: ?Value,
        /// `null` for a deletion, which git writes as the zero name.
        new: ?Value,
        name: []const u8,

        /// An object name, or a symbolic ref's target, which git writes as
        /// `ref:<target>`.
        pub const Value = union(enum) { oid: Oid, symbolic: []const u8 };
    };

    /// `reference-transaction <state>`, with one line per ref on its
    /// standard input: `<old> SP <new> SP <ref> LF`. In `preparing` and
    /// `prepared` it may refuse the transaction; in the other two its status
    /// is ignored, as git ignores it.
    pub fn referenceTransaction(
        runner: *Runner,
        io: Io,
        kind: hash.Kind,
        state: TransactionState,
        updates: []const RefUpdate,
    ) Self.Error!Ran {
        var input: std.Io.Writer.Allocating = .init(runner.gpa);
        defer input.deinit();
        for (updates) |u| {
            writeValue(&input.writer, kind, u.old) catch return error.OutOfMemory;
            input.writer.writeByte(' ') catch return error.OutOfMemory;
            writeValue(&input.writer, kind, u.new) catch return error.OutOfMemory;
            input.writer.print(" {s}\n", .{u.name}) catch return error.OutOfMemory;
        }
        const request: Request = .{ .args = &.{@tagName(state)}, .input = input.written() };
        return switch (state) {
            .preparing, .prepared => runner.block(io, "reference-transaction", request),
            .committed, .aborted => runner.run(io, "reference-transaction", request),
        };
    }

    /// What rewrote the commits `post-rewrite` is told about.
    pub const RewriteCommand = enum { amend, rebase };

    /// One rewritten commit: `<old> SP <new> [SP <extra>] LF`.
    pub const Rewrite = struct {
        old: Oid,
        new: Oid,
        extra: []const u8 = "",
    };

    /// `post-rewrite <command>`, after `commit --amend` or a rebase has
    /// rewritten commits. It cannot undo anything.
    pub fn postRewrite(runner: *Runner, io: Io, command: RewriteCommand, rewrites: []const Rewrite) Self.Error!Ran {
        return runner.postRewriteBy(io, command, rewrites, null);
    }

    /// `postRewrite` from a `git commit --amend`, which exports its author
    /// as the commit hooks see it.
    pub fn postRewriteBy(runner: *Runner, io: Io, command: RewriteCommand, rewrites: []const Rewrite, author: ?object.Signature) Self.Error!Ran {
        var date_buf: [64]u8 = undefined;
        var vars: [3]program.Var = undefined;
        var n: usize = 0;
        if (author) |who| {
            vars[0] = .{ .name = "GIT_AUTHOR_NAME", .value = who.name };
            vars[1] = .{ .name = "GIT_AUTHOR_EMAIL", .value = who.email };
            vars[2] = .{ .name = "GIT_AUTHOR_DATE", .value = formatDate(&date_buf, who) };
            n = 3;
        }
        var input: std.Io.Writer.Allocating = .init(runner.gpa);
        defer input.deinit();
        var a: [hash.max_hex_len]u8 = undefined;
        var b: [hash.max_hex_len]u8 = undefined;
        for (rewrites) |r| {
            input.writer.print("{s} {s}", .{ r.old.hex(&a), r.new.hex(&b) }) catch return error.OutOfMemory;
            if (r.extra.len != 0) input.writer.print(" {s}", .{r.extra}) catch return error.OutOfMemory;
            input.writer.writeByte('\n') catch return error.OutOfMemory;
        }
        return runner.run(io, "post-rewrite", .{ .args = &.{@tagName(command)}, .input = input.written(), .set = vars[0..n] });
    }
};

/// Whether the file at `path` is git-lfs's own hook for `event`; one that
/// cannot be read is not.
fn gitLfsHookFile(io: Io, event: []const u8, path: []const u8) Io.Cancelable!bool {
    var buf: [hook_input.Limit.lfs_hook.bytes()]u8 = undefined;
    const file = disk_names.openFile(io, .cwd(), path, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    defer file.close(io);
    const text = hook_input.head(io, file, .lfs_hook, &buf) catch |err| return if (err == error.Canceled) error.Canceled else false;
    if (text.len > 1024) return false;
    return isGitLfsHook(event, text);
}

fn writeValue(w: *Io.Writer, kind: hash.Kind, value: ?Runner.RefUpdate.Value) Io.Writer.Error!void {
    var hex: [hash.max_hex_len]u8 = undefined;
    const v = value orelse return w.writeAll(Oid.zero(kind).hex(&hex));
    switch (v) {
        .oid => |oid| try w.writeAll(oid.hex(&hex)),
        .symbolic => |target| try w.print("ref:{s}", .{target}),
    }
}

/// `@<secs> <±hhmm>`, the form git exports `GIT_AUTHOR_DATE` in.
fn formatDate(buf: *[64]u8, who: object.Signature) []const u8 {
    const sign: u8 = if (who.offset_minutes < 0) '-' else '+';
    const abs: u16 = @abs(who.offset_minutes);
    return std.mem.print(buf, "@{d} {c}{d:0>2}{d:0>2}", .{ who.when_secs, sign, abs / 60, abs % 60 }) catch
        aegis.assert.never("an i64 is at most twenty characters and an i16 offset's hours and minutes seven, well under 64");
}

/// Read `hook.<name>.*` in git's way: an event list per name in the order the
/// configuration last named it, an empty `event` value clearing the name
/// from every event, and the last `command` and `enabled` winning.
fn readConfigured(
    arena: Allocator,
    config: *const config_mod.Config,
    disabled_events: *std.ArrayList([]const u8),
    event_jobs: *std.ArrayList(EventJobs),
) (Allocator.Error || error{MalformedValue})![]const Configured {
    const Pair = struct { name: []const u8, event: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    var commands: std.StringHashMapUnmanaged([]const u8) = .empty;
    var disabled: std.StringHashMapUnmanaged(void) = .empty;
    var parallel: std.StringHashMapUnmanaged(void) = .empty;
    // Every name a `parallel` was given for, read or not: git's sign that
    // the name is a hook's.
    var parallel_named: std.StringHashMapUnmanaged(void) = .empty;

    for (config.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.section, "hook")) continue;
        if (entry.subsection.len == 0) continue;
        const name = entry.subsection;
        const raw = entry.value orelse "";
        const value = try arena.dupe(u8, raw);
        if (std.ascii.eqlIgnoreCase(entry.name, "event")) {
            var i: usize = 0;
            while (i < pairs.items.len) {
                const p = pairs.items[i];
                if (std.mem.eql(u8, p.name, name) and (value.len == 0 or std.mem.eql(u8, p.event, value))) {
                    _ = pairs.orderedRemove(i);
                } else i += 1;
            }
            if (value.len != 0) try pairs.append(arena, .{ .name = name, .event = value });
        } else if (std.ascii.eqlIgnoreCase(entry.name, "command")) {
            try commands.put(arena, name, value);
        } else if (std.ascii.eqlIgnoreCase(entry.name, "enabled")) {
            // git_parse_maybe_bool: an unrecognised value is no value,
            // and is ignored.
            const on = (config_mod.parseBool(value) catch null) orelse continue;
            if (on) _ = disabled.remove(name) else try disabled.put(arena, name, {});
        } else if (std.ascii.eqlIgnoreCase(entry.name, "parallel")) {
            // git's "must be a boolean, ignoring": a value it cannot read
            // leaves what was there.
            const on = config_mod.parseBool(value) catch {
                try parallel_named.put(arena, name, {});
                continue;
            };
            try parallel_named.put(arena, name, {});
            if (on) try parallel.put(arena, name, {}) else _ = parallel.remove(name);
        } else if (std.ascii.eqlIgnoreCase(entry.name, "jobs")) {
            // `hook.<event>.jobs`, the last that reads deciding.
            const n = jobsOf(entry.value) orelse continue;
            for (event_jobs.items) |*e| {
                if (std.mem.eql(u8, e.event, name)) {
                    e.jobs = n;
                    break;
                }
            } else try event_jobs.append(arena, .{ .event = try arena.dupe(u8, name), .jobs = n });
        }
    }

    const out = try arena.alloc(Configured, pairs.items.len);
    for (pairs.items, out) |p, *c| {
        c.* = .{
            .name = p.name,
            .event = p.event,
            .command = commands.get(p.name),
            .disabled = disabled.contains(p.name),
            .parallel = parallel.contains(p.name),
        };
    }

    // `hook.<event>.enabled = false` for a name that is not itself a hook
    // turns the event's configured hooks off.
    var it = disabled.keyIterator();
    while (it.next()) |key| {
        const is_hook = commands.contains(key.*) or parallel_named.contains(key.*) or for (pairs.items) |p| {
            if (std.mem.eql(u8, p.name, key.*)) break true;
        } else false;
        if (!is_hook) try disabled_events.append(arena, key.*);
    }
    return out;
}

/// A `hook.jobs` or `hook.<event>.jobs` value as git's
/// `resolve_hook_config_jobs` takes it: a count above zero, or `-1` for as
/// many as there are processors; `null` for what it ignores.
fn jobsOf(value: ?[]const u8) ?u32 {
    const text = value orelse return null;
    const n = config_mod.parseInteger(c_int, text) catch return null;
    if (n == -1) return std.math.cast(u32, std.Thread.getCpuCount() catch 1) orelse std.math.maxInt(u32);
    if (n > 0) return std.math.cast(u32, n);
    return null;
}

/// The configured hook named after an event, which git refuses, or `null`.
fn misnamed(configured: []const Configured) ?[]const u8 {
    for (configured) |hook| {
        for (events) |name| {
            if (std.mem.eql(u8, hook.name, name)) return hook.name;
        }
    }
    return null;
}

/// Whether `err` says the hook itself could not be started — it is not an
/// executable, or it names an interpreter that is not there — rather than
/// that this process ran out of something.
fn cannotStart(err: program.Error) bool {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.InvalidExe,
        error.IsDir,
        error.FileNotFound,
        error.NotDir,
        error.FileBusy,
        error.SymLinkLoop,
        error.InvalidName,
        error.NameTooLong,
        error.BadPathName,
        => true,
        else => false,
    };
}

fn runsOnWindows(io: Io, path: []const u8) Io.Cancelable!bool {
    if (std.ascii.endsWithIgnoreCase(path, ".exe")) {
        disk_names.access(io, .cwd(), path) catch |err| return if (err == error.Canceled) error.Canceled else false;
        return true;
    }
    const file = disk_names.openFile(io, .cwd(), path, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    defer file.close(io);
    var buf: [hook_input.Limit.shebang.bytes()]u8 = undefined;
    const head = hook_input.head(io, file, .shebang, &buf) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return std.mem.eql(u8, head, "#!");
}

//=========================================================================
// Tests
//=========================================================================

const testing = std.testing;
const testgit = @import("testing/git.zig");
const helpers = @import("testing/helpers.zig");

/// An environment for a hook: the machine's `PATH`, and a `GIT_DIR` and
/// `GIT_INDEX_FILE` planted to prove the runner takes them away.
fn testEnviron(gpa: Allocator) !std.process.Environ.Map {
    var map = try testgit.programEnviron(gpa);
    errdefer map.deinit();
    try map.put("GIT_DIR", "/nowhere/.git");
    try map.put("GIT_INDEX_FILE", "/nowhere/index");
    try map.put("RELIC_KEPT", "kept");
    return map;
}

fn openRunner(gpa: Allocator, io: Io, repo: *testgit.Repo, environ: *const std.process.Environ.Map, config_text: []const u8) !struct { runner: Runner, config: config_mod.Config, git_dir: fs.OwnedDir } {
    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    errdefer git_dir.deinit(io);
    var work = fs.OwnedDir.init(try repo.dir.openDir(io, ".", .{ .iterate = true }));
    defer work.deinit(io);
    var config = try config_mod.Config.parseText(gpa, config_text, .local);
    errdefer config.deinit();
    const runner = try Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(git_dir.borrow().*),
        .common_dir = .of(git_dir.borrow().*),
        .work_dir = .of(work.borrow().*),
    }, .{ .environ = environ }, .{ .output = .capture });
    return .{ .runner = runner, .config = config, .git_dir = git_dir.move() };
}

test "a hook runs from the top of the working tree with git's arguments, and nothing that points elsewhere" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();

    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/post-merge", "context", "");

    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    const ran = try opened.runner.postMerge(io, .{ .squash = true });
    try expect.equal(@as(u32, 1), ran.count);
    try testing.expect(ran.succeeded());
    try testing.expectEqualStrings(
        "args=1 1\ntop\ndir=unset index=unset prefix= kept=kept\nto-stderr\n",
        opened.runner.captured.items,
    );
}

test "a hook that is not executable is passed over and said to be" {
    // Windows has no executable bit; git runs named hook programs there.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try repo.writeFile(io, ".git/hooks/pre-rebase", "#!/bin/sh\nexit 1\n");

    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    const ran = try opened.runner.preRebase(io, "main", null);
    try expect.equal(@as(u32, 0), ran.count);
    try testing.expect(ran.passed_over);
    try testing.expect(!opened.runner.exists(io, "pre-rebase"));
}

test "an executable hook with no #! line is run by sh, as git's is" {
    // git for Windows runs only a file that names its interpreter.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    repo.defaults = &testgit.settings_with_hooks;
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    for ([_][]const u8{ "echo \"ran $# $1\"\n", "" }) |text| {
        for ([_][]const u8{ ".git/hooks/post-merge", ".git/hooks/pre-rebase" }) |path| {
            try repo.writeFile(io, path, text);
            const file = try repo.dir.openFile(io, path, .{});
            defer file.close(io);
            try file.setPermissions(io, .fromMode(0o755));
        }
        const git_said = try gitStderr(gpa, io, &repo, &.{ "hook", "run", "post-merge", "--", "1" });
        defer gpa.free(git_said);

        var opened = try openRunner(gpa, io, &repo, &environ, "");
        defer opened.git_dir.deinit(io);
        defer opened.config.deinit();
        defer opened.runner.deinit();
        const ran = try opened.runner.postMerge(io, .{ .squash = true });
        try testing.expect(ran.succeeded());
        try testing.expectEqualStrings(git_said, opened.runner.captured.items);
        const blocking = try opened.runner.preRebase(io, "main", null);
        try expect.equal(@as(u32, 1), blocking.count);
        try testing.expect(blocking.succeeded());
    }
}

test "a blocking hook that fails is a named refusal carrying its status" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/pre-rebase", "reject", "3\nno: ");

    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    try expect.failure(error.HookRejected, opened.runner.preRebase(io, "origin/main", "topic"));
    try testing.expectEqualStrings("pre-rebase", opened.runner.failure.event());
    try expect.equal(@as(?u32, 3), opened.runner.failure.status());
    try testing.expectEqualStrings("no: origin/main topic\n", opened.runner.captured.items);
}

test "core.hooksPath moves the hooks, relative to where they run" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/post-merge", "text", "shared\n");
    try testgit.fixtureHook(gpa, io, repo.dir, "tools/hooks/post-merge", "text", "moved\n");

    var opened = try openRunner(gpa, io, &repo, &environ, "[core]\n\thooksPath = tools/hooks\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    _ = try opened.runner.postMerge(io, .{ .squash = false });
    try testing.expectEqualStrings("moved\n", opened.runner.captured.items);
}

test "an empty core.hooksPath runs no hook, not even an executable at the top of the working tree named for one, as git runs none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    repo.defaults = &testgit.settings_with_hooks;
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    for ([_][]const u8{ "post-checkout", ".git/hooks/post-checkout" }) |path| try testgit.fixtureHook(gpa, io, repo.dir, path, "text", "ran\n");
    try repo.exec(io, &.{ "-c", "core.hooksPath=", "commit", "-q", "--allow-empty", "-m", "one" });
    const git_said = try gitStderr(gpa, io, &repo, &.{ "-c", "core.hooksPath=", "checkout", "-q", "-b", "other" });
    defer gpa.free(git_said);
    try testing.expectEqualStrings("", git_said);

    var opened = try openRunner(gpa, io, &repo, &environ, "[core]\n\thooksPath =\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    const ran = try opened.runner.postCheckout(io, .zero(.sha1), .zero(.sha1), .branch);
    try expect.equal(@as(u32, 0), ran.count);
    try testing.expectEqualStrings("", opened.runner.captured.items);
    try testing.expect(!opened.runner.exists(io, "post-checkout"));
}

test "configured hooks run first, in the order last named, through the shell" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/post-merge", "arg", "file ");

    const text =
        \\[hook "second"]
        \\    event = post-merge
        \\    command = echo second \"$1\"
        \\[hook "first"]
        \\    event = post-merge
        \\    command = echo first
        \\[hook "off"]
        \\    event = post-merge
        \\    command = echo off
        \\    enabled = false
        \\[hook "second"]
        \\    event = post-merge
        \\
    ;
    var opened = try openRunner(gpa, io, &repo, &environ, text);
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    const ran = try opened.runner.postMerge(io, .{ .squash = true });
    try expect.equal(@as(u32, 3), ran.count);
    try testing.expectEqualStrings("first 1\nsecond 1 1\nfile 1\n", opened.runner.captured.items);

    // git runs the same hooks in the same order.
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try repo.exec(io, &.{ "branch", "side" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "b" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    var config_file = try opened.git_dir.borrow().*.openFile(io, "config", .{ .mode = .read_write });
    defer config_file.close(io);
    try config_file.writePositionalAll(io, text, try config_file.length(io));
    // Hooks declared in the configuration are git 2.54's.
    const printed = try gitStderr(gpa, io, &repo, &.{ "-c", "core.hooksPath=.git/hooks", "merge", "-q", "--squash", "main" });
    defer gpa.free(printed);
    try testing.expectEqualStrings("first 1\nsecond 1 1\nfile 1\n", printed);
}

test "an event's configured hooks can be turned off while its file still runs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/post-merge", "text", "file\n");
    var opened = try openRunner(gpa, io, &repo, &environ,
        \\[hook "one"]
        \\    event = post-merge
        \\    command = echo one
        \\[hook "post-merge"]
        \\    enabled = false
        \\
    );
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    _ = try opened.runner.postMerge(io, .{ .squash = false });
    try testing.expectEqualStrings("file\n", opened.runner.captured.items);
}

test "a configured hook named after an event is refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    var opened = try openRunner(gpa, io, &repo, &environ, "[hook \"pre-commit\"]\n\tevent = post-merge\n\tcommand = true\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    try expect.failure(error.HookNameIsAnEvent, opened.runner.postMerge(io, .{ .squash = false }));
    try testing.expectEqualStrings("pre-commit", opened.runner.refused);
}

test "a configured hook with no command is refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    var opened = try openRunner(gpa, io, &repo, &environ, "[hook \"lint\"]\n\tevent = pre-commit\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    try expect.failure(error.HookCommandMissing, opened.runner.preCommit(io, .{ .index_path = "/i" }));
    try testing.expectEqualStrings("lint", opened.runner.refused);
}

test "pre-push, reference-transaction and post-rewrite read git's lines" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    for ([_][]const u8{ "pre-push", "reference-transaction", "post-rewrite" }) |name| {
        var path_buf: [64]u8 = undefined;
        const path = try std.mem.print(&path_buf, ".git/hooks/{s}", .{name});
        try testgit.fixtureHook(gpa, io, repo.dir, path, "args_stdin", "");
    }
    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();

    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    _ = try opened.runner.prePush(io, "origin", "file:///r", &.{
        .{ .local_ref = "refs/heads/main", .local = one, .remote_ref = "refs/heads/main", .remote = two },
        .{ .local_ref = "(delete)", .local = Oid.zero(.sha1), .remote_ref = "refs/heads/old", .remote = one },
    });
    _ = try opened.runner.referenceTransaction(io, .sha1, .prepared, &.{
        .{ .old = null, .new = .{ .oid = one }, .name = "refs/heads/new" },
        .{ .old = .{ .oid = one }, .new = null, .name = "refs/heads/gone" },
        .{ .old = null, .new = .{ .symbolic = "refs/heads/new" }, .name = "HEAD" },
    });
    _ = try opened.runner.postRewrite(io, .amend, &.{.{ .old = one, .new = two }});
    try testing.expectEqualStrings(
        "pre-push origin file:///r\n" ++
            "refs/heads/main " ++ @as([40]u8, @splat('1')) ++ " refs/heads/main " ++ @as([40]u8, @splat('2')) ++ "\n" ++
            "(delete) " ++ @as([40]u8, @splat('0')) ++ " refs/heads/old " ++ @as([40]u8, @splat('1')) ++ "\n" ++
            "reference-transaction prepared\n" ++
            @as([40]u8, @splat('0')) ++ " " ++ @as([40]u8, @splat('1')) ++ " refs/heads/new\n" ++
            @as([40]u8, @splat('1')) ++ " " ++ @as([40]u8, @splat('0')) ++ " refs/heads/gone\n" ++
            @as([40]u8, @splat('0')) ++ " ref:refs/heads/new HEAD\n" ++
            "post-rewrite amend\n" ++
            @as([40]u8, @splat('1')) ++ " " ++ @as([40]u8, @splat('2')) ++ "\n",
        opened.runner.captured.items,
    );
}

test "a hook that fails where it cannot stop anything is reported, not raised" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/reference-transaction", "status", "1\n");
    try testgit.fixtureHook(gpa, io, repo.dir, ".git/hooks/post-checkout", "status", "2\n");
    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const committed = try opened.runner.referenceTransaction(io, .sha1, .committed, &.{});
    try testing.expect(!committed.succeeded());
    try expect.failure(error.HookRejected, opened.runner.referenceTransaction(io, .sha1, .preparing, &.{}));
    const checkout = try opened.runner.postCheckout(io, one, one, .branch);
    try expect.equal(@as(?u32, 2), checkout.failure.?.status());
}

/// Run git and return what it printed on standard error.
fn gitStderr(gpa: Allocator, io: Io, repo: *testgit.Repo, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, testgit.program());
    try argv.appendSlice(gpa, repo.defaults);
    try argv.appendSlice(gpa, args);
    const result = try testgit.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = repo.dir }, .environ_map = repo.environMap() });
    gpa.free(result.stdout);
    return result.stderr;
}

test "git-lfs's hooks are known by their text from every release, and nothing else is" {
    const current = "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { printf >&2 \"\\n%s\\n\\n\" \"This repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting the 'post-merge' file in the hooks directory (set by 'core.hookspath'; usually '.git/hooks').\"; exit 2; }\ngit lfs post-merge \"$@\"\n";
    try testing.expect(isGitLfsHook("post-merge", current));
    try testing.expect(!isGitLfsHook("post-commit", current));
    // Indented, as git-lfs's own comparison forgives.
    try testing.expect(isGitLfsHook("pre-push", "  #!/bin/sh\n\tgit lfs pre-push \"$@\"\n\n"));
    try testing.expect(isGitLfsHook("pre-push", "#!/bin/sh\ngit lfs push --stdin $*"));
    try testing.expect(!isGitLfsHook("post-checkout", "#!/bin/sh\ngit lfs pre-push \"$@\"\n"));
    try testing.expect(!isGitLfsHook("post-merge", "#!/bin/sh\ngit lfs post-merge \"$@\"\necho more\n"));
    try testing.expect(!isGitLfsHook("pre-commit", current));
}

test "an event's hooks run hook.jobs at once when each may, their output whole in the order they started, as git's" {
    const gpa = testing.allocator;
    const io = testing.io;
    // Whether the two ran at once is seen, not timed: the first waits for
    // the second to have started, which it can only have done beside it,
    // and leaves what it saw in `first.saw`. Where they should run at once
    // it waits up to ten seconds, which no start takes, however slow the
    // build (ThreadSanitizer's is several times slower: a bound on the time
    // the pair took failed there); where they should not, one second, the
    // time a start that should not have happened has to show itself.
    const first = "[hook \"first\"]\n\tevent = pre-commit\n\tcommand = \"echo first start >&2; : > first.started; n=0; " ++
        "while [ ! -e second.started ] && [ $n -lt {d} ]; do sleep 0.05; n=$((n+1)); done; " ++
        "if [ -e second.started ]; then echo together > first.saw; else echo alone > first.saw; fi; echo first end\"\n";
    const second = "[hook \"second\"]\n\tevent = pre-commit\n\tcommand = \"echo second start >&2; : > second.started; echo second end\"\n";
    const Case = struct { extra: []const u8, at_once: bool };
    const cases = [_]Case{
        .{ .extra = "", .at_once = false },
        .{ .extra = "[hook]\n\tjobs = 2\n", .at_once = false },
        .{ .extra = "[hook]\n\tjobs = 2\n[hook \"first\"]\n\tparallel = true\n[hook \"second\"]\n\tparallel = true\n", .at_once = true },
        .{ .extra = "[hook]\n\tjobs = -1\n[hook \"first\"]\n\tparallel = true\n[hook \"second\"]\n\tparallel = true\n", .at_once = true },
        .{ .extra = "[hook]\n\tjobs = 2\n[hook \"first\"]\n\tparallel = true\n", .at_once = false },
        .{ .extra = "[hook \"pre-commit\"]\n\tjobs = 2\n[hook \"first\"]\n\tparallel = true\n[hook \"second\"]\n\tparallel = true\n", .at_once = true },
        .{ .extra = "[hook]\n\tjobs = 2\n[hook \"pre-commit\"]\n\tjobs = 1\n[hook \"first\"]\n\tparallel = true\n[hook \"second\"]\n\tparallel = true\n", .at_once = false },
    };
    for (cases, 0..) |case, n| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        const waits: u32 = if (case.at_once) 200 else 20;
        const text = try gpa.print(first ++ second ++ "{s}", .{ waits, case.extra });
        defer gpa.free(text);
        try repo.writeFile(io, ".git/config-hooks", text);
        try repo.exec(io, &.{ "config", "include.path", "config-hooks" });
        const git_said = try gitStderr(gpa, io, &repo, &.{ "hook", "run", "pre-commit" });
        defer gpa.free(git_said);
        for ([_][]const u8{ "first.started", "second.started", "first.saw" }) |marker| try repo.dir.deleteFile(io, marker);

        var environ = try testEnviron(gpa);
        defer environ.deinit();
        var opened = try openRunner(gpa, io, &repo, &environ, text);
        defer opened.git_dir.deinit(io);
        defer opened.config.deinit();
        defer opened.runner.deinit();
        const ran = try opened.runner.run(io, "pre-commit", .{});
        try expect.equal(@as(u32, 2), ran.count);
        const saw = try repo.dir.readFileAlloc(io, "first.saw", gpa, .limited(64));
        defer gpa.free(saw);
        testing.expectEqualStrings(if (case.at_once) "together\n" else "alone\n", saw) catch |err| {
            std.debug.print("hooks case {d}\n", .{n});
            return err;
        };
        testing.expectEqualStrings(git_said, opened.runner.captured.items) catch |err| {
            std.debug.print("hooks case {d}\n", .{n});
            return err;
        };
    }
}

test "what hooks run at once say goes after what the host's log has, not over it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, ".git/config-hooks", "[hook]\n\tjobs = 2\n" ++
        "[hook \"first\"]\n\tevent = pre-commit\n\tparallel = true\n\tcommand = \"echo first\"\n" ++
        "[hook \"second\"]\n\tevent = pre-commit\n\tparallel = true\n\tcommand = \"echo second\"\n");
    try repo.exec(io, &.{ "config", "include.path", "config-hooks" });
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    {
        const log = try repo.dir.createFile(io, "log", .{});
        defer log.close(io);
        try log.writeStreamingAll(io, "the host began\n");
        var host = try testgit.spawn(gpa, io, .{
            .argv = &.{ helpers.path(.hooks_host), "pre-commit" },
            .cwd = .{ .dir = repo.dir },
            .environ_map = &environ,
            .stderr = .{ .file = log },
        });
        defer host.deinit(io);
        switch (try host.wait(io)) {
            .exited => |code| try expect.equal(0, code),
            else => return error.TestUnexpectedResult,
        }
        try log.writeStreamingAll(io, "the host ended\n");
    }
    const said = try repo.readFile(io, "log");
    defer gpa.free(said);
    try testing.expectEqualStrings("the host began\nfirst\nsecond\nthe host ended\n", said);
}

test "commit-msg and post-checkout hooks run one at a time whatever hook.jobs says, as under git commit and git checkout" {
    const gpa = testing.allocator;
    const io = testing.io;
    // The first gives the second a second to show itself beside it.
    const text = "[hook]\n\tjobs = 2\n" ++
        "[hook \"first\"]\n\tparallel = true\n\tevent = commit-msg\n\tevent = post-checkout\n\tcommand = \"n=0; " ++
        "while [ ! -e second.started ] && [ $n -lt 20 ]; do sleep 0.05; n=$((n+1)); done; " ++
        "if [ -e second.started ]; then echo together >> saw; else echo alone >> saw; fi; : \"\n" ++
        "[hook \"second\"]\n\tparallel = true\n\tevent = commit-msg\n\tevent = post-checkout\n\tcommand = \": > second.started; : \"\n";
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, ".git/config-hooks", text);
    try repo.exec(io, &.{ "config", "include.path", "config-hooks" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.dir.deleteFile(io, "second.started");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "other" });
    try repo.dir.deleteFile(io, "second.started");

    var environ = try testEnviron(gpa);
    defer environ.deinit();
    var opened = try openRunner(gpa, io, &repo, &environ, text);
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    _ = try opened.runner.commitMsg(io, .{ .index_path = "index" }, "message");
    try repo.dir.deleteFile(io, "second.started");
    _ = try opened.runner.postCheckout(io, .zero(.sha1), .zero(.sha1), .branch);
    const saw = try repo.readFile(io, "saw");
    defer gpa.free(saw);
    try testing.expectEqualStrings("alone\nalone\nalone\nalone\n", saw);
}

/// An allocator that notes a call made while another is under way: what a
/// caller's own that is not thread-safe would break at.
const OneAtATime = struct {
    child: Allocator,
    busy: aegis.Atomic(Busy) = .init(.idle),
    met: aegis.Atomic(Met) = .init(.never),

    const Busy = enum(u8) { idle, busy };
    const Met = enum(u8) { never, once };

    fn allocator(a: *OneAtATime) Allocator {
        return .{ .ptr = a, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn enter(ctx: *anyopaque) *OneAtATime {
        const a: *OneAtATime = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` installs it, on a OneAtATime
        if (a.busy.swap(.busy, .acquire) == .busy) a.met.store(.once, .monotonic);
        // Long enough for another task to come in where one can.
        for (0..2000) |_| std.atomic.spinLoopHint();
        return a;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const a = enter(ctx);
        defer a.busy.store(.idle, .release);
        return a.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const a = enter(ctx);
        defer a.busy.store(.idle, .release);
        return a.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const a = enter(ctx);
        defer a.busy.store(.idle, .release);
        return a.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const a = enter(ctx);
        defer a.busy.store(.idle, .release);
        a.child.rawFree(memory, alignment, ret_addr);
    }
};

test "hooks run at once share the runner's allocator one call at a time" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    var watched: OneAtATime = .{ .child = gpa };
    var opened = try openRunner(watched.allocator(), io, &repo, &environ, "[hook]\n\tjobs = 3\n" ++
        "[hook \"one\"]\n\tevent = post-merge\n\tcommand = \"echo one; :\"\n\tparallel = true\n" ++
        "[hook \"two\"]\n\tevent = post-merge\n\tcommand = \"echo two; :\"\n\tparallel = true\n" ++
        "[hook \"three\"]\n\tevent = post-merge\n\tcommand = \"echo three; :\"\n\tparallel = true\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    for (0..4) |_| {
        const ran = try opened.runner.postMerge(io, .{});
        try expect.equal(@as(u32, 3), ran.count);
    }
    try expect.equal(OneAtATime.Met.never, watched.met.load(.monotonic));
    try testing.expect(std.mem.startsWith(u8, opened.runner.captured.items, "one\ntwo\nthree\n"));
}

/// What stands in for git-lfs's hooks in the tests: it says yes.
const AgreeingLfs = struct {
    interface: LfsHooks = .{ .vtable = &.{ .run = run } },

    fn run(_: *LfsHooks, _: Io, _: []const u8, _: LfsHooks.Handed) Io.Cancelable!bool {
        return true;
    }
};

test "a cancel that lands in reading whether a hook is git-lfs's is returned, not taken for a hook to start" {
    // Windows has no executable bit; the hook would be found another way.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const shakedown = @import("shakedown");
    const testing_io = @import("testing/io.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    try repo.writeFile(io, ".git/hooks/post-merge", "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { printf >&2 \"\\n%s\\n\\n\" \"This repository is configured for Git LFS but 'git-lfs' was not found on your path. If you no longer wish to use Git LFS, remove this hook by deleting the 'post-merge' file in the hooks directory (set by 'core.hookspath'; usually '.git/hooks').\"; exit 2; }\ngit lfs post-merge \"$@\"\n");
    {
        const file = try repo.dir.openFile(io, ".git/hooks/post-merge", .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }
    var opened = try openRunner(gpa, io, &repo, &environ, "");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    var lfs: AgreeingLfs = .{};
    opened.runner.options.lfs = &lfs.interface;
    const Merge = struct {
        runner: *Runner,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(m: *@This(), fio: Io) !void {
            const ran = try m.runner.postMerge(fio, .{});
            try testing.expect(ran.lfs_native);
        }
        // Returned: the runner has an error to return it with.
        pub fn check(_: *@This(), _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const at = injected orelse return result;
            if (at.fault == .cancel) try expect.failure(error.Canceled, result);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var merge: Merge = .{ .runner = &opened.runner };
    try testing_io.everyCancel(gpa, io, &merge);
}

test "a cancel that lands in one of an event's hooks run at once starts none of the others" {
    const shakedown = @import("shakedown");
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var environ = try testEnviron(gpa);
    defer environ.deinit();
    var opened = try openRunner(gpa, io, &repo, &environ, "[hook]\n\tjobs = 2\n" ++
        "[hook \"one\"]\n\tevent = pre-commit\n\tcommand = echo > ran-one\n\tparallel = true\n" ++
        "[hook \"two\"]\n\tevent = pre-commit\n\tcommand = echo > ran-two\n\tparallel = true\n" ++
        "[hook \"three\"]\n\tevent = pre-commit\n\tcommand = echo > ran-three\n\tparallel = true\n");
    defer opened.git_dir.deinit(io);
    defer opened.config.deinit();
    defer opened.runner.deinit();
    // No second task, so this one runs the hooks one after another. The
    // first cancelation point after that refusal is in the first hook's
    // run: the nth call after it is canceled, n counting up past the calls
    // a cancel cannot land in, until one lands.
    var n: u32 = 1;
    while (n <= 64) : (n += 1) {
        const plan = [_]shakedown.IoPlan.Entry{
            .{ .at = .{ .nth = .{ .call = .groupConcurrent, .n = 1 } }, .fault = .{ .fail = error.ConcurrencyUnavailable } },
            .{ .at = .{ .nth = .{ .n = n, .after = 0 } }, .fault = .cancel },
        };
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        if (opened.runner.run(faults.io(), "pre-commit", .{})) |_| {
            for ([_][]const u8{ "ran-one", "ran-two", "ran-three" }) |name| try repo.dir.deleteFile(io, name);
            continue;
        } else |err| try expect.equal(error.Canceled, err);
        for ([_][]const u8{ "ran-two", "ran-three" }) |name| try expect.failure(error.FileNotFound, repo.dir.access(io, name, .{}));
        return;
    }
    return error.TestUnexpectedResult;
}

// The input seam's own tests, reached from here as preflight's test imports ask.
test {
    _ = @import("hooks/input.zig");
}
