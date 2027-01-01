//! relic's receive-pack held to git's: real git pushes to it — handed it as
//! `--receive-pack` — and to its own, and what each push reported, what
//! the hooks were shown and what the refs ended as are compared, push by
//! push: creations, fast-forwards and refusals by `receive.*`, deletions,
//! hooks that decline, atomic pushes, push options, hidden refs, a
//! checked-out branch, in protocol v0, v1 and v2.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const suite = @import("../testing/helpers.zig");
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");
const program = @import("../process.zig").program;
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const safe = @import("../repo/safe.zig");
const push_mod = @import("push.zig");
const fetch_mod = @import("fetch.zig");
const testnet = @import("../testing/net.zig");
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");
const pkt_line = @import("../codec.zig").pkt_line;
const local = @import("local.zig");
const receive_pack = @import("receive_pack.zig");

const zero = "0000000000000000000000000000000000000000";

/// Hooks that write what they were shown to `hook.log` in the git
/// directory, the quarantine and what it holds included, and say a word
/// back to the pusher -- `update` on standard output, standard error and
/// standard output again, which git relays in that order; `update` declines a branch named `declined…`, and
/// `pre-receive` declines everything while `decline-pre-receive` exists,
/// and takes three seconds while `slow` does.
/// `update` for `refs/heads/meddle` moves refs behind the push's back,
/// while `meddle` exists: `race` back one commit, `made` created, `gone`
/// deleted. `reference-transaction` logs every state and line.
const hook_scripts = [_][2][]const u8{
    .{
        "pre-receive",
        \\#!/bin/sh
        \\echo "pre-receive options=$GIT_PUSH_OPTION_COUNT $GIT_PUSH_OPTION_0 $GIT_PUSH_OPTION_1" >>hook.log
        \\while read old new ref; do
        \\  echo "pre-receive $old $new $ref" >>hook.log
        \\  if test "$new" != "
        ++ zero ++
            \\"; then git cat-file -e "$new" && echo "pre-receive reads $ref" >>hook.log; fi
            \\done
            \\test -n "$GIT_QUARANTINE_PATH" && test -d "$GIT_QUARANTINE_PATH" && echo "pre-receive quarantined" >>hook.log
            \\test -z "$GIT_PUSH_CERT" || { echo "pre-receive cert $GIT_PUSH_CERT_STATUS $GIT_PUSH_CERT_SIGNER $GIT_PUSH_CERT_KEY ${GIT_PUSH_CERT_NONCE:+nonce} $GIT_PUSH_CERT_NONCE_STATUS" >>hook.log; git cat-file blob "$GIT_PUSH_CERT" | sed -e '/^-----BEGIN/,$d' -e 's/^\(pusher [^ ]*\) .*/\1/' -e 's/^pushee .*/pushee/' -e 's/^nonce .*/nonce/' >>hook.log; }
            \\echo "hook says pre-receive"
            \\test ! -e slow || sleep 3
            \\test ! -e decline-pre-receive
            \\
    },
    .{
        "update",
        \\#!/bin/sh
        \\echo "update $1 $2 $3" >>hook.log
        \\echo "hook says update out"; echo "hook says update err" >&2; echo "hook says update out again"
        \\case "$1" in refs/heads/declined*) echo "hook says no to $1"; exit 1;; esac
        \\if test "$1" = refs/heads/meddle && test -e meddle; then
        \\  git update-ref refs/heads/race refs/heads/race~1
        \\  git update-ref refs/heads/made refs/heads/main
        \\  git update-ref -d refs/heads/gone
        \\fi
        \\exit 0
        \\
    },
    .{
        "post-receive",
        \\#!/bin/sh
        \\echo "post-receive options=$GIT_PUSH_OPTION_COUNT" >>hook.log
        \\while read old new ref; do echo "post-receive $old $new $ref" >>hook.log; done
        \\test -z "$GIT_QUARANTINE_PATH" || echo "post-receive quarantined" >>hook.log
        \\test -z "$GIT_PUSH_CERT" || { echo "post-receive cert $GIT_PUSH_CERT_STATUS $GIT_PUSH_CERT_SIGNER $GIT_PUSH_CERT_KEY ${GIT_PUSH_CERT_NONCE:+nonce} $GIT_PUSH_CERT_NONCE_STATUS" >>hook.log; git cat-file blob "$GIT_PUSH_CERT" | sed -e '/^-----BEGIN/,$d' -e 's/^\(pusher [^ ]*\) .*/\1/' -e 's/^pushee .*/pushee/' -e 's/^nonce .*/nonce/' >>hook.log; }
        \\
    },
    .{
        "reference-transaction",
        \\#!/bin/sh
        \\echo "reference-transaction $1" >>hook.log
        \\while read old new ref; do echo "  $old $new $ref" >>hook.log; done
        \\
    },
    .{
        "post-update",
        \\#!/bin/sh
        \\echo "post-update $*" >>hook.log
        \\
    },
};

/// A `proc-receive` hook that logs what receive-pack sends it and answers
/// from files in the git directory: `proc-receive.version` its version
/// packets (`version=1` when there is none), `proc-receive.report` its
/// report (`ok` for each ref it was handed when there is none),
/// `proc-receive.exit` its exit status. It reads push options when its
/// version packets ask for them, and exits at once while
/// `proc-receive.gone` exists.
const proc_receive_hook =
    \\#!/bin/sh
    \\readpkt() {
    \\  len=$(dd bs=1 count=4 2>/dev/null)
    \\  test -n "$len" || exit 1
    \\  test "$len" = 0000 && return 1
    \\  line=$(dd bs=1 count=$((0x$len - 4)) 2>/dev/null | tr '\0' ' ')
    \\}
    \\pkt() { printf '%04x%s' $((${#1} + 4)) "$1"; }
    \\test -e proc-receive.gone && exit 1
    \\while readpkt; do echo "proc-receive version $line" >>hook.log; done
    \\if test -e proc-receive.version; then cat proc-receive.version; else pkt version=1; printf 0000; fi
    \\refs=
    \\while readpkt; do echo "proc-receive command $line" >>hook.log; refs="$refs ${line##* }"; done
    \\if grep -q push-options proc-receive.version 2>/dev/null; then
    \\  while readpkt; do echo "proc-receive option $line" >>hook.log; done
    \\fi
    \\echo "hook says proc-receive" >&2
    \\if test -e proc-receive.report; then cat proc-receive.report
    \\else for ref in $refs; do pkt "ok $ref"; done; printf 0000; fi
    \\exit $(cat proc-receive.exit 2>/dev/null || echo 0)
    \\
;

/// Two repositories alike, one pushed to through git's receive-pack and
/// one through relic's, and a source to push from.
const Pair = struct {
    gpa: Allocator,
    io: Io,
    root: testing.TmpDir,
    env: std.process.Environ.Map,
    source: testgit.Repo,
    theirs: []u8,
    ours: []u8,
    helper: []u8,
    /// `-c` settings for the pushing git, which reach either server too.
    settings: []const []const u8 = &.{},

    fn init(gpa: Allocator, io: Io, bare: bool, settings: []const [2][]const u8) !Pair {
        return initFormat(gpa, io, bare, "files", settings);
    }

    fn initFormat(gpa: Allocator, io: Io, bare: bool, ref_format: []const u8, settings: []const [2][]const u8) !Pair {
        var p: Pair = .{ .gpa = gpa, .io = io, .root = testing.tmpDir(.{ .iterate = true }), .env = undefined, .source = undefined, .theirs = &.{}, .ours = &.{}, .helper = &.{} };
        errdefer p.root.cleanup();
        p.env = try testremote.environ(gpa);
        errdefer p.env.deinit();
        p.source = try testgit.Repo.init(gpa, io, &.{});
        errdefer p.source.deinit();
        try testremote.addCommits(gpa, io, &p.source, 0, 3);
        try p.source.exec(io, &.{ "tag", "-a", "v1", "-m", "one" });
        const root_path = try testremote.absolutePath(gpa, io, p.root.dir);
        defer gpa.free(root_path);
        p.theirs = try gpa.print("{s}/theirs", .{root_path});
        p.ours = try gpa.print("{s}/ours", .{root_path});
        p.helper = try gpa.dupe(u8, suite.path(.receive_pack_helper));
        // git hands `--receive-pack` to the shell, which takes a backslash
        // as an escape.
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, p.helper, '\\', '/');
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            const format_arg = try gpa.print("--ref-format={s}", .{ref_format});
            defer gpa.free(format_arg);
            if (bare) {
                try p.git(p.root.dir, &.{ "init", "-q", "--bare", "-b", "main", format_arg, target });
            } else {
                try p.git(p.root.dir, &.{ "init", "-q", "-b", "main", format_arg, target });
            }
            var dir = try Io.Dir.cwd().openDir(io, target, .{});
            defer dir.close(io);
            // git's receive-pack starts its auto maintenance detached,
            // which would move objects while they are compared.
            try p.git(dir, &.{ "config", "receive.autogc", "false" });
            for (settings) |kv| try p.git(dir, &.{ "config", kv[0], kv[1] });
            const git_dir = if (bare) "." else ".git";
            for (hook_scripts) |hook| {
                const name = try gpa.print("{s}/hooks/{s}", .{ git_dir, hook[0] });
                defer gpa.free(name);
                try dir.writeFile(io, .{ .sub_path = name, .data = hook[1] });
                // Windows has no mode bits: git for Windows and relic run a
                // hook by its `#!` line.
                if (builtin.target.os.tag != .windows) {
                    const file = try dir.openFile(io, name, .{});
                    defer file.close(io);
                    try file.setPermissions(io, .fromMode(0o755));
                }
            }
        }
        return p;
    }

    fn deinit(p: *Pair) void {
        p.gpa.free(p.theirs);
        p.gpa.free(p.ours);
        p.gpa.free(p.helper);
        p.source.deinit();
        p.env.deinit();
        p.root.cleanup();
    }

    fn git(p: *Pair, dir: Io.Dir, args: []const []const u8) !void {
        const out = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, args, "", true);
        p.gpa.free(out);
    }

    /// What a push said, and how the git that made it ended.
    const Pushed = struct {
        term: program.Term,
        report: []u8,
        remote_lines: []u8,
        /// Everything on its standard error.
        stderr: []u8,

        fn deinit(pushed: *Pushed, allocator: Allocator) void {
            allocator.free(pushed.report);
            allocator.free(pushed.remote_lines);
            allocator.free(pushed.stderr);
            pushed.* = undefined;
        }

        fn same(a: *const Pushed, b: *const Pushed) bool {
            return std.meta.eql(a.term, b.term) and std.mem.eql(u8, a.report, b.report) and std.mem.eql(u8, a.remote_lines, b.remote_lines);
        }

        fn print(pushed: *const Pushed, who: []const u8) void {
            std.debug.print("{s} ({any}) reported:\n{s}and wrote on its standard error:\n{s}\n", .{ who, pushed.term, pushed.report, pushed.stderr });
        }
    };

    /// `git push --porcelain` from the source to `target`, through
    /// relic's receive-pack when `ours`: how it ended, the status lines, what
    /// the server said on `remote:` lines from the hooks, and all it wrote on
    /// its standard error.
    fn push(p: *Pair, target: []const u8, ours: bool, args: []const []const u8) !Pushed {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(p.gpa);
        try argv.append(p.gpa, "git");
        try argv.appendSlice(p.gpa, p.settings);
        try argv.appendSlice(p.gpa, &.{ "push", "--porcelain" });
        if (ours) try argv.appendSlice(p.gpa, &.{ "--receive-pack", p.helper });
        const url = try p.gpa.print("file://{s}", .{target});
        defer p.gpa.free(url);
        try argv.append(p.gpa, url);
        try argv.appendSlice(p.gpa, args);
        const outcome = try program.run(p.gpa, p.io, .{ .environ = &p.env }, .{ .argv = argv.items, .cwd = .{ .dir = .of(p.source.dir) } }, .{});
        defer p.gpa.free(outcome.stdout);
        errdefer p.gpa.free(outcome.stderr);
        var report: std.ArrayList(u8) = .empty;
        errdefer report.deinit(p.gpa);
        var lines = std.mem.tokenizeScalar(u8, outcome.stdout, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "To ")) continue;
            try report.print(p.gpa, "{s}\n", .{line});
        }
        var remote: std.ArrayList(u8) = .empty;
        errdefer remote.deinit(p.gpa);
        var err_lines = std.mem.tokenizeScalar(u8, outcome.stderr, '\n');
        while (err_lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "remote: hook says") or std.mem.startsWith(u8, line, "remote: error:")) try remote.print(p.gpa, "{s}\n", .{std.mem.trimEnd(u8, line, " \r")});
        }
        const lines_kept = try report.toOwnedSlice(p.gpa);
        errdefer p.gpa.free(lines_kept);
        return .{ .term = outcome.term, .report = lines_kept, .remote_lines = try remote.toOwnedSlice(p.gpa), .stderr = outcome.stderr };
    }

    /// The same push to both, held to the same outcome.
    fn both(p: *Pair, args: []const []const u8) !void {
        return p.bothAt("", args);
    }

    /// `both`, each repository reached at `<path><suffix>`.
    fn bothAt(p: *Pair, suffix: []const u8, args: []const []const u8) !void {
        const their_path = try std.mem.concat(p.gpa, u8, &.{ p.theirs, suffix });
        defer p.gpa.free(their_path);
        const our_path = try std.mem.concat(p.gpa, u8, &.{ p.ours, suffix });
        defer p.gpa.free(our_path);
        var theirs = try p.push(their_path, false, args);
        defer theirs.deinit(p.gpa);
        var ours = try p.push(our_path, true, args);
        defer ours.deinit(p.gpa);
        try expectSamePush(&theirs, &ours, args);
        try p.expectSame();
    }

    /// Both pushes said the same and ended the same. Where they did not, what
    /// each said is printed whole; and a git whose own push ended in an error
    /// with no ref reported, or by a signal, failed, and is no reference.
    fn expectSamePush(theirs: *const Pushed, ours: *const Pushed, args: []const []const u8) !void {
        if (theirs.same(ours)) return;
        std.debug.print("push {s}\n", .{args[args.len - 1]});
        theirs.print("git's side");
        ours.print("relic's side");
        if (theirs.report.len == 0) try testgit.expectEnd(theirs.term, theirs.stderr, &.{0});
        if (theirs.term != .exited) try testgit.expectEnd(theirs.term, theirs.stderr, &.{});
        try testing.expectEqualStrings(theirs.report, ours.report);
        try expect.equal(theirs.term, ours.term);
        try testing.expectEqualStrings(theirs.remote_lines, ours.remote_lines);
    }

    /// Both ended with the same refs, the same hook log and no quarantine
    /// left; relic's passes git's own check.
    fn expectSame(p: *Pair) !void {
        const listed = [2][]const u8{ p.theirs, p.ours };
        var refs: [2][]u8 = undefined;
        var logs: [2][]u8 = undefined;
        for (listed, 0..) |target, i| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            refs[i] = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, &.{ "for-each-ref", "--format=%(refname) %(objectname)" }, "", true);
            const git_dir = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, &.{ "rev-parse", "--git-dir" }, "", true);
            defer p.gpa.free(git_dir);
            const log_path = try p.gpa.print("{s}/hook.log", .{std.mem.trimEnd(u8, git_dir, "\n")});
            defer p.gpa.free(log_path);
            logs[i] = dir.readFileAlloc(p.io, log_path, p.gpa, .unlimited) catch try p.gpa.dupe(u8, "");
            const objects = try p.gpa.print("{s}/objects", .{std.mem.trimEnd(u8, git_dir, "\n")});
            defer p.gpa.free(objects);
            var objects_dir = try dir.openDir(p.io, objects, .{ .iterate = true });
            defer objects_dir.close(p.io);
            var it = objects_dir.iterate();
            while (try it.next(p.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "tmp_objdir-") and !std.mem.startsWith(u8, entry.name, "incoming-"));
        }
        defer for (refs) |r| p.gpa.free(r);
        defer for (logs) |l| p.gpa.free(l);
        try testing.expectEqualStrings(refs[0], refs[1]);
        try testing.expectEqualStrings(logs[0], logs[1]);
        // Stored alike: loose below the unpack limit, in packs above it.
        var stored: [2][]u8 = undefined;
        for (listed, 0..) |target, i| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            const counted = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, &.{ "count-objects", "-v" }, "", true);
            defer p.gpa.free(counted);
            var kept: std.ArrayList(u8) = .empty;
            var lines = std.mem.tokenizeScalar(u8, counted, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "count:") or std.mem.startsWith(u8, line, "in-pack:") or std.mem.startsWith(u8, line, "packs:")) try kept.print(p.gpa, "{s}\n", .{line});
            }
            stored[i] = try kept.toOwnedSlice(p.gpa);
        }
        defer for (stored) |text| p.gpa.free(text);
        try testing.expectEqualStrings(stored[0], stored[1]);
        var ours = try Io.Dir.cwd().openDir(p.io, p.ours, .{});
        defer ours.close(p.io);
        try p.git(ours, &.{ "fsck", "--strict", "--no-dangling" });
    }

    /// The same git command in both repositories.
    fn gitBoth(p: *Pair, args: []const []const u8) !void {
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            try p.git(dir, args);
        }
    }

    /// How many keepalives a push from the source to `target` hears,
    /// through relic's receive-pack when `ours`: the empty channel-one
    /// packets git's packet trace shows as `sideband< \1`.
    fn keepalives(p: *Pair, target: []const u8, ours: bool, args: []const []const u8) !usize {
        var env = try p.env.clone(p.gpa);
        defer env.deinit();
        try env.put("GIT_TRACE_PACKET", "1");
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(p.gpa);
        try argv.appendSlice(p.gpa, &.{ "git", "push", "-q" });
        if (ours) try argv.appendSlice(p.gpa, &.{ "--receive-pack", p.helper });
        const url = try p.gpa.print("file://{s}", .{target});
        defer p.gpa.free(url);
        try argv.append(p.gpa, url);
        try argv.appendSlice(p.gpa, args);
        var outcome = try program.run(p.gpa, p.io, .{ .environ = &env }, .{ .argv = argv.items, .cwd = .{ .dir = .of(p.source.dir) } }, .{});
        defer outcome.deinit(p.gpa);
        try testgit.expectEnd(outcome.term, outcome.stderr, &.{0});
        var count: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, outcome.stderr, '\n');
        while (lines.next()) |line| {
            if (std.mem.endsWith(u8, line, "sideband< \\1")) count += 1;
        }
        return count;
    }

    /// A copy of the bare repository `target`, beside it with `suffix` after
    /// its name: its path, the caller's.
    fn copyOfTarget(p: *Pair, target: []const u8, suffix: []const u8) ![]u8 {
        const path = try p.gpa.print("{s}{s}", .{ target, suffix });
        errdefer p.gpa.free(path);
        var from = try Io.Dir.cwd().openDir(p.io, target, .{ .iterate = true });
        defer from.close(p.io);
        try Io.Dir.cwd().createDirPath(p.io, path);
        var to = try Io.Dir.cwd().openDir(p.io, path, .{});
        defer to.close(p.io);
        try testgit.copyTree(p.gpa, p.io, from, to);
        return path;
    }

    /// The same file in both git directories, or none with `null`.
    fn fileBoth(p: *Pair, name: []const u8, data: ?[]const u8, mode: u16) !void {
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            if (data) |bytes| {
                try dir.writeFile(p.io, .{ .sub_path = name, .data = bytes });
                // Windows has no mode bits to set.
                if (builtin.target.os.tag != .windows) {
                    const file = try dir.openFile(p.io, name, .{});
                    defer file.close(p.io);
                    try file.setPermissions(p.io, .fromMode(mode));
                }
            } else dir.deleteFile(p.io, name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    /// What `proc-receive` answers with in a bare pair: `lines` as packets,
    /// `{old}` and `{new}` in them the source's `main~1` and `main`, then a
    /// flush; `null` for the hook's own answer.
    fn procSays(p: *Pair, name: []const u8, lines: ?[]const []const u8) !void {
        const these = lines orelse return p.fileBoth(name, null, 0o644);
        const old = try p.source.line(p.io, &.{ "rev-parse", "main~1" });
        defer p.gpa.free(old);
        const new = try p.source.line(p.io, &.{ "rev-parse", "main" });
        defer p.gpa.free(new);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(p.gpa);
        for (these) |line| {
            const a = try std.mem.replaceOwned(u8, p.gpa, line, "{old}", old);
            defer p.gpa.free(a);
            const b = try std.mem.replaceOwned(u8, p.gpa, a, "{new}", new);
            defer p.gpa.free(b);
            try out.print(p.gpa, "{x:0>4}{s}", .{ b.len + 4, b });
        }
        try out.appendSlice(p.gpa, "0000");
        try p.fileBoth(name, out.items, 0o644);
    }

    /// An SSH key the source signs with, made beside the repositories, and
    /// the servers' allowed signers naming it when `known`.
    fn signWith(p: *Pair, name: []const u8, known: bool) !void {
        const dir = Io.Dir.path.dirname(p.ours).?;
        const key = try p.gpa.print("{s}/{s}", .{ dir, name });
        defer p.gpa.free(key);
        p.gpa.free(try testgit.runSigner(p.gpa, p.io, .{ .argv = &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key }, .environ_map = &p.env }));
        const public_path = try p.gpa.print("{s}.pub", .{key});
        defer p.gpa.free(public_path);
        const public = try Io.Dir.cwd().readFileAlloc(p.io, public_path, p.gpa, .limited(4096));
        defer p.gpa.free(public);
        const allowed = try p.gpa.print("{s}/allowed", .{dir});
        defer p.gpa.free(allowed);
        if (known) {
            const line = try p.gpa.print("{s}@example.com namespaces=\"git\" {s}", .{ name, public });
            defer p.gpa.free(line);
            try Io.Dir.cwd().writeFile(p.io, .{ .sub_path = allowed, .data = line });
        }
        try p.source.setConfig(p.io, "gpg.format", "ssh");
        try p.source.setConfig(p.io, "user.signingKey", key);
        try p.gitBoth(&.{ "config", "gpg.ssh.allowedSignersFile", allowed });
    }

    /// `git status` and `git ls-files -s` alike in git's working tree at
    /// `<theirs><suffix>` and relic's at `<ours><suffix>`.
    fn expectSameWorktrees(p: *Pair, suffix: []const u8) !void {
        var said: [2][2][]u8 = undefined;
        for ([_][]const u8{ p.theirs, p.ours }, 0..) |target, i| {
            const path = try p.gpa.print("{s}{s}", .{ target, suffix });
            defer p.gpa.free(path);
            var dir = try Io.Dir.cwd().openDir(p.io, path, .{});
            defer dir.close(p.io);
            said[i][0] = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, &.{ "status", "--porcelain", "--untracked-files=all" }, "", true);
            said[i][1] = try testremote.gitInputEnv(p.gpa, p.io, dir, &p.env, &.{ "ls-files", "-s" }, "", true);
        }
        defer for (said) |pair| for (pair) |text| p.gpa.free(text);
        try testing.expectEqualStrings(said[0][0], said[1][0]);
        try testing.expectEqualStrings(said[0][1], said[1][1]);
    }

    /// The same git command in both working trees at `<target><suffix>`.
    fn gitBothAt(p: *Pair, suffix: []const u8, args: []const []const u8) !void {
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            const path = try p.gpa.print("{s}{s}", .{ target, suffix });
            defer p.gpa.free(path);
            var dir = try Io.Dir.cwd().openDir(p.io, path, .{});
            defer dir.close(p.io);
            try p.git(dir, args);
        }
    }

    /// The source's history ends at `at`, as a clone with a depth leaves it.
    fn cutSource(p: *Pair, at: []const u8) !void {
        const oid = try p.source.line(p.io, &.{ "rev-parse", at });
        defer p.gpa.free(oid);
        const text = try p.gpa.print("{s}\n", .{oid});
        defer p.gpa.free(text);
        try p.source.writeFile(p.io, ".git/shallow", text);
    }

    /// Both of a bare pair ended with the same shallow boundary, or none.
    fn expectSameBoundary(p: *Pair) !void {
        var said: [2][]u8 = undefined;
        for ([_][]const u8{ p.theirs, p.ours }, &said) |target, *text| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            text.* = dir.readFileAlloc(p.io, "shallow", p.gpa, .unlimited) catch |err| switch (err) {
                error.FileNotFound => try p.gpa.dupe(u8, "(none)"),
                else => |e| return e,
            };
        }
        defer for (said) |text| p.gpa.free(text);
        try testing.expectEqualStrings(said[0], said[1]);
    }

    fn markBoth(p: *Pair, name: []const u8, present: bool, bare: bool) !void {
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(p.io, target, .{});
            defer dir.close(p.io);
            const path = try p.gpa.print("{s}{s}", .{ if (bare) "" else ".git/", name });
            defer p.gpa.free(path);
            if (present) try dir.writeFile(p.io, .{ .sub_path = path, .data = "" }) else try dir.deleteFile(p.io, path);
        }
    }
};

test "what a pre-receive hook writes into the quarantine is kept with the push, as git keeps it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    // git's own object, read-only as git leaves one.
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "hooks/pre-receive", .data = "#!/bin/sh\ncat >/dev/null\necho kept | git hash-object -w --stdin >>hook.log\n" });
    }
    const listed = try p.source.runInput(io, &.{ "hash-object", "--stdin" }, "kept\n");
    defer gpa.free(listed);
    try p.both(&.{"main:refs/heads/main"});
    try p.gitBoth(&.{ "cat-file", "-e", std.mem.trimEnd(u8, listed, "\n") });
}

test "a pre-receive hook reads what a repository holds whose path has a colon in it, as under git's receive-pack" {
    // Windows allows no such name.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    for ([_]*[]u8{ &p.theirs, &p.ours }, [_][]const u8{ "theirs", "ours" }, [_][]const u8{ "the:irs", "ou:rs" }) |path, was, name| {
        try p.root.dir.rename(was, p.root.dir, name, io);
        const parent = Io.Dir.path.dirname(path.*).?;
        const moved = try gpa.print("{s}/{s}", .{ parent, name });
        gpa.free(path.*);
        path.* = moved;
    }
    try p.both(&.{"main~1:refs/heads/main"});
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "hooks/pre-receive", .data = "#!/bin/sh\nwhile read old new ref; do git cat-file -e \"$old\" || exit 1; echo \"has $old\" >>hook.log; done\n" });
    }
    try p.both(&.{"main:refs/heads/main"});
}

test "git pushes to relic's receive-pack as to its own: refs, refusals, hooks and their quarantine" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{
        .{ "receive.denyNonFastForwards", "true" },
        .{ "receive.advertisePushOptions", "true" },
        .{ "receive.hideRefs", "refs/hidden" },
        .{ "receive.fsckObjects", "true" },
        .{ "receive.procReceiveRefs", "refs/for" },
    });
    defer p.deinit();
    // Creations, a tag with them.
    try p.both(&.{ "main:refs/heads/main", "v1", "main~1:refs/heads/side" });
    try testremote.addCommits(gpa, io, &p.source, 3, 1);
    // A fast-forward, and a non-fast-forward denyNonFastForwards refuses.
    try p.both(&.{ "main:refs/heads/main", "+main~3:refs/heads/side" });
    // A deletion, and a deletion of nothing.
    try p.both(&.{ ":refs/heads/side", ":refs/heads/never" });
    // The update hook declining one ref of several.
    try p.both(&.{ "main:refs/heads/declined", "main:refs/heads/accepted" });
    // Atomic: the one refusal refuses both.
    try p.both(&.{ "--atomic", "main:refs/heads/declined-too", "main:refs/heads/atomic" });
    try p.both(&.{ "--atomic", "main:refs/heads/atomic-a", "main~1:refs/heads/atomic-b" });
    // Push options for the hooks.
    try p.both(&.{ "-o", "first", "-o", "second", "main:refs/heads/optioned" });
    // A ref for a proc-receive hook, which neither repository has.
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/beside-for" });
    // A hidden ref.
    try p.both(&.{"main:refs/hidden/x"});
    // In protocol v1 and v2 (which receive-pack answers in v0).
    p.settings = &.{ "-c", "protocol.version=1" };
    try p.both(&.{"main:refs/heads/v1"});
    p.settings = &.{ "-c", "protocol.version=2" };
    try p.both(&.{"main:refs/heads/v2"});
    p.settings = &.{};
    // A commit fsck refuses: the pack is not taken.
    const tree = try p.source.line(io, &.{ "rev-parse", "main^{tree}" });
    defer gpa.free(tree);
    const bad_text = try gpa.print("tree {s}\nauthor A <a@example.com> 1 +0000\ncommitter no email 1 +0000\n\nbad\n", .{tree});
    defer gpa.free(bad_text);
    const bad = try testremote.gitInput(gpa, io, p.source.dir, &.{ "hash-object", "-t", "commit", "--literally", "-w", "--stdin" }, bad_text);
    defer gpa.free(bad);
    try p.source.exec(io, &.{ "update-ref", "refs/heads/bad", std.mem.trimEnd(u8, bad, "\n") });
    try p.both(&.{ "bad:refs/heads/bad", "main:refs/heads/beside-bad" });
    // pre-receive declining the whole push: nothing of it stays.
    try p.markBoth("decline-pre-receive", true, true);
    try testremote.addCommits(gpa, io, &p.source, 4, 1);
    try p.both(&.{ "main:refs/heads/main", "main:refs/heads/new" });
    try p.markBoth("decline-pre-receive", false, true);
}

test "a malformed receive.denyDeletes or denyNonFastForwards refuses the push, as git dies on it, where the default would allow it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    try p.both(&.{ "main:refs/heads/main", "main~1:refs/heads/side" });
    try testremote.addCommits(gpa, io, &p.source, 3, 1);
    for ([_][]const u8{ "receive.denyDeletes", "receive.denyNonFastForwards" }) |key| {
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(io, target, .{});
            defer dir.close(io);
            try p.git(dir, &.{ "config", key, "maybe" });
        }
        // A deletion and a rewind: refused by both, the refs as they were.
        try p.both(&.{ ":refs/heads/side", "+main~3:refs/heads/main" });
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(io, target, .{});
            defer dir.close(io);
            try p.git(dir, &.{ "config", "--unset", key });
        }
    }
}

test "a receive.denyCurrentBranch written with no value refuses, as git reads a bare name as true" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, false, &.{});
    defer p.deinit();
    try p.both(&.{"main~1:refs/heads/main"});
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        const config = try dir.readFileAlloc(io, ".git/config", gpa, .unlimited);
        defer gpa.free(config);
        const with = try gpa.print("{s}[receive]\n\tdenyCurrentBranch\n", .{config});
        defer gpa.free(with);
        try dir.writeFile(io, .{ .sub_path = ".git/config", .data = with });
    }
    try p.both(&.{"main:refs/heads/main"});
}

test "a push to a checked-out branch is refused as git refuses it, and taken when told to ignore it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, false, &.{});
    defer p.deinit();
    try p.both(&.{"main:refs/heads/main"});
    try p.both(&.{"main:refs/heads/other"});
    try p.both(&.{":refs/heads/main"});
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        try p.git(dir, &.{ "config", "receive.denyCurrentBranch", "ignore" });
        try p.git(dir, &.{ "config", "receive.denyDeleteCurrent", "warn" });
    }
    try p.both(&.{"main:refs/heads/main"});
    try p.both(&.{":refs/heads/main"});
}

test "relic pushes to a repository on this machine through its receive-pack, hooks run with the caller's permission" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, p.source.dir, .{});
    defer repo.deinit(io);
    const who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    // Without permission to run programs, a repository with hooks refuses.
    try expect.failure(error.RemoteHooksNotRun, push_mod.push(gpa, io, &repo, p.ours, .{ .means = testnet.means(null), .hooks = null, .who = who, .refspecs = &.{"main:refs/heads/main"} }));
    var theirs = try p.push(p.theirs, false, &.{ "main:refs/heads/main", "main:refs/heads/declined" });
    defer theirs.deinit(gpa);
    try testgit.expectEnd(theirs.term, theirs.stderr, &.{1});
    var outcome = try push_mod.push(gpa, io, &repo, p.ours, .{ .hooks = null, .who = who, .refspecs = &.{ "main:refs/heads/main", "main:refs/heads/declined" }, .means = .{ .programs = .{ .environ = &p.env }, .network = &testnet.network } });
    defer outcome.deinit();
    try expect.equal(@as(usize, 2), outcome.refs.len);
    try expect.equal(push_mod.RefResult.Status.ok, outcome.refs[0].status);
    try expect.equal(push_mod.RefResult.Status.rejected_by_remote, outcome.refs[1].status);
    try testing.expectEqualStrings("hook declined", outcome.refs[1].message.?);
    try p.expectSame();
}

test "a push's refs go in two transactions that refuse a ref alone, as git 2.55 batches them" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "files", "reftable" }) |format| {
        var p = try Pair.initFormat(gpa, io, true, format, &.{});
        defer p.deinit();
        try p.both(&.{ "main:refs/heads/main", "main~1:refs/heads/x", "main~1:refs/heads/race", "main:refs/heads/gone", "main:refs/heads/lp", "main:refs/heads/pp", "main:refs/heads/lc/d", "main:refs/heads/pc/d", "main:refs/heads/g1", "main:refs/heads/g2" });
        // Some in packed-refs, some loose, which the files backend checks
        // apart.
        try p.gitBoth(&.{ "pack-refs", "--include", "refs/heads/p*" });
        // Names in conflict with refs there, loose and packed, above and
        // below, and with each other, in both orders, beside refs that go
        // ahead; the deletion first, so a directory can take its place.
        try p.both(&.{ "main~1:refs/heads/main/sub", "main~2:refs/heads/ok", "main:refs/heads/n", "main:refs/heads/n/m", ":refs/heads/x", "main:refs/heads/x/y", "main:refs/heads/lp/x", "main:refs/heads/pp/x", "main:refs/heads/lc", "main:refs/heads/pc", "main:refs/heads/z/a", "main:refs/heads/z", "main:refs/heads/z/b" });
        // Refs moved behind the push's back by a hook: an old value gone,
        // a ref made that the push creates, and, in the deletions' own
        // transaction, one deleted that the push deletes.
        try p.markBoth("meddle", true, true);
        try p.both(&.{ "main:refs/heads/race", "main:refs/heads/made", "main~2:refs/heads/meddle", "main:refs/heads/after" });
        try p.gitBoth(&.{ "update-ref", "refs/heads/gone", "main" });
        try p.both(&.{ ":refs/heads/meddle", ":refs/heads/gone" });
        try p.markBoth("meddle", false, true);
    }
}

test "a proc-receive hook takes the refs it is given, and says what it made of them, as git 2.55 hears it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{
        .{ "receive.advertisePushOptions", "true" },
        .{ "receive.procReceiveRefs", "refs/for/" },
    });
    defer p.deinit();
    try p.fileBoth("hooks/proc-receive", proc_receive_hook, 0o755);
    try p.both(&.{ "main~1:refs/heads/main", "v1" });
    // The hook's own answer: ok for each, its refs untouched here.
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/beside", "main:refs/for/main/topic" });
    // What it made of them: another ref, its old and new values, forced,
    // several for one; in report-status-v2 and the hooks after.
    try p.procSays("proc-receive.report", &.{ "ok refs/for/main", "option refname refs/heads/main", "option old-oid {old}", "option new-oid {new}", "ok refs/for/next", "option refname refs/heads/next", "option new-oid {new}", "option forced-update", "ok refs/for/next", "option refname refs/heads/next2" });
    try p.both(&.{ "main:refs/for/main", "main:refs/for/next", "main:refs/heads/plain" });
    // Refusals, with and without a reason, and a ref it does not answer for.
    try p.procSays("proc-receive.report", &.{ "ng refs/for/main not today", "ng refs/for/next" });
    try p.both(&.{ "main:refs/for/main", "main:refs/for/next", "main:refs/for/third" });
    // fall-through: receive-pack updates it after all.
    try p.procSays("proc-receive.report", &.{ "ok refs/for/main", "option fall-through", "ok refs/for/next" });
    try p.both(&.{ "main:refs/for/main", "main:refs/for/next" });
    // What breaks its protocol: an unknown ref, one it was not given, a bad
    // status, a line with no ref, an option with no ok before it.
    try p.procSays("proc-receive.report", &.{ "option refname refs/heads/x", "ok refs/heads/nowhere", "ok refs/heads/main", "option refname refs/heads/y", "bad refs/for/main", "ok", "ok refs/for/main" });
    try p.both(&.{ "main:refs/for/main", "main~1:refs/heads/main" });
    // Answering nothing; exiting with a failure after answering; a version
    // it cannot speak; gone before it is asked anything.
    try p.procSays("proc-receive.report", &.{});
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/after-nothing" });
    try p.procSays("proc-receive.report", null);
    try p.fileBoth("proc-receive.exit", "1\n", 0o644);
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/after-exit" });
    try p.both(&.{ "--atomic", "main:refs/for/main", "main:refs/heads/atomic-exit" });
    try p.fileBoth("proc-receive.exit", null, 0o644);
    try p.procSays("proc-receive.version", &.{"version=2"});
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/after-v2" });
    try p.procSays("proc-receive.version", null);
    try p.fileBoth("proc-receive.gone", "", 0o644);
    try p.both(&.{ "main:refs/for/main", "main:refs/heads/after-gone" });
    try p.fileBoth("proc-receive.gone", null, 0o644);
    // Push options, which it asks for; atomic, which it is told of, where
    // its refusal refuses the rest.
    try p.procSays("proc-receive.version", &.{"version=1\x00push-options"});
    try p.both(&.{ "-o", "first", "-o", "second", "main:refs/for/main" });
    try p.both(&.{ "--atomic", "main:refs/for/main", "main:refs/heads/atomic-ok" });
    try p.procSays("proc-receive.report", &.{"ng refs/for/main no"});
    try p.both(&.{ "--atomic", "main:refs/for/main", "main:refs/heads/atomic-no" });
}

test "receive.procReceiveRefs takes creations, deletions or other updates, and refs outside a prefix, as git matches them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{.{ "receive.procReceiveRefs", "a:refs/review" }});
    defer p.deinit();
    try p.gitBoth(&.{ "config", "--add", "receive.procReceiveRefs", "dm!:refs/heads/" });
    try p.gitBoth(&.{ "config", "--add", "receive.procReceiveRefs", "!:refs/never" });
    try p.fileBoth("hooks/proc-receive", proc_receive_hook, 0o755);
    try p.both(&.{ "main~1:refs/heads/main", "v1", "main:refs/reviewed/x" });
    try p.gitBoth(&.{ "update-ref", "refs/review/x", "main~1" });
    // A creation under refs/review, an update there, an update under
    // refs/heads and one outside it, and a tag's deletion.
    try p.both(&.{ "main:refs/review/new", "main:refs/review/x", "main:refs/heads/main", "+main~1:refs/reviewed/x", ":refs/tags/v1" });
}

test "a signed push's certificate is checked and handed to the receive hooks, as git 2.55 hands it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{
        .{ "receive.certNonceSeed", "a seed" },
        .{ "receive.advertisePushOptions", "true" },
    });
    defer p.deinit();
    try p.signWith("signer", true);
    try p.both(&.{ "--signed", "main~1:refs/heads/main", "v1" });
    // Push options, which the certificate carries too; a deletion; a push
    // signed only because the server asks.
    try p.both(&.{ "--signed", "-o", "first", "-o", "second", "main:refs/heads/main", ":refs/tags/v1" });
    try p.both(&.{ "--signed=if-asked", "main:refs/heads/asked" });
    // A key the allowed signers do not name.
    try p.signWith("stranger", false);
    try p.both(&.{ "--signed", "main~1:refs/heads/stranger" });
}

test "a server that asks for no certificate takes an unsigned push, and git refuses to send a signed one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    try p.signWith("signer", true);
    try p.both(&.{ "--signed=if-asked", "main:refs/heads/main" });
    try p.both(&.{ "--signed", "main:refs/heads/signed" });
}

test "denyCurrentBranch=updateInstead brings the working tree along with its branch, or refuses as git does, push-to-checkout deciding when there is one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, false, &.{.{ "receive.denyCurrentBranch", "updateInstead" }});
    defer p.deinit();
    // The branch unborn: its files appear.
    try p.both(&.{"main~2:refs/heads/main"});
    try p.expectSameWorktrees("");
    // A change not staged, then a staged one, then an untracked file where
    // the push puts one: each refused, the working tree left.
    try p.fileBoth("src/a.txt", "changed\n", 0o644);
    try p.both(&.{"main~1:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.gitBothAt("", &.{ "add", "src/a.txt" });
    try p.both(&.{"main~1:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.gitBothAt("", &.{ "reset", "-q", "--hard" });
    try p.fileBoth("files/1.txt", "in the way\n", 0o644);
    try p.both(&.{"main~1:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.fileBoth("files/1.txt", null, 0o644);
    // Clean: the branch and the working tree move together.
    try p.both(&.{"main~1:refs/heads/main"});
    try p.expectSameWorktrees("");
    // A push-to-checkout hook decides in place of all that.
    try p.fileBoth(".git/hooks/push-to-checkout",
        \\#!/bin/sh
        \\echo "push-to-checkout $1 ${GIT_DIR:+git-dir} ${GIT_WORK_TREE:+work-tree}" >>hook.log
        \\test ! -e decline-checkout || exit 1
        \\exec git read-tree -u -m HEAD "$1"
        \\
    , 0o755);
    try p.markBoth("decline-checkout", true, false);
    try p.both(&.{"main:refs/heads/main"});
    try p.markBoth("decline-checkout", false, false);
    try p.both(&.{"main:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.fileBoth(".git/hooks/push-to-checkout", null, 0o644);
    // A linked working tree with the branch: it is the one brought along;
    // and deleting a checked-out branch is still refused.
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        const linked = try gpa.print("{s}-linked", .{target});
        defer gpa.free(linked);
        try p.git(dir, &.{ "worktree", "add", "-q", "-b", "side", linked, "HEAD~2" });
    }
    try p.both(&.{"main:refs/heads/side"});
    try p.expectSameWorktrees("-linked");
    try p.both(&.{":refs/heads/side"});
}

test "a branch a working tree holds is guarded whichever way the repository is reached, as git's receive-pack guards it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, false, &.{});
    defer p.deinit();
    try p.both(&.{"main~2:refs/heads/start"});
    try p.gitBothAt("", &.{ "checkout", "-q", "-b", "main", "start" });
    for ([_][]const u8{ p.theirs, p.ours }) |target| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        const linked = try gpa.print("{s}-linked", .{target});
        defer gpa.free(linked);
        try p.git(dir, &.{ "worktree", "add", "-q", "-b", "side", linked, "main" });
    }
    // Through `.git`, through the linked working tree, and each other's
    // branch from there.
    for ([_][]const u8{ "/.git", "-linked", "" }) |way| for ([_][]const u8{ "main:refs/heads/main", "main:refs/heads/side" }) |spec| {
        try p.bothAt(way, &.{spec});
    };
    try p.expectSameWorktrees("");
    // A rebase stopped there still holds its branch, and so does a
    // bisection.
    try p.gitBothAt("", &.{ "checkout", "-q", "-b", "stopped", "main" });
    try p.gitBothAt("", &.{ "commit", "-q", "--allow-empty", "-m", "stopped" });
    const editor: []const u8 = "GIT_SEQUENCE_EDITOR";
    try p.env.put(editor, "echo break >");
    try p.gitBothAt("", &.{ "rebase", "-q", "-i", "main" });
    _ = p.env.swapRemove(editor);
    try p.bothAt("", &.{"+main:refs/heads/stopped"});
    try p.gitBothAt("", &.{ "rebase", "--abort" });
    try p.gitBothAt("", &.{ "bisect", "start" });
    try p.gitBothAt("", &.{ "checkout", "-q", "--detach" });
    try p.bothAt("/.git", &.{"+main:refs/heads/stopped"});
    try p.gitBothAt("", &.{ "bisect", "reset" });
    try p.gitBothAt("", &.{ "checkout", "-q", "main" });
    // updateInstead brings the tree along that holds the branch.
    try p.gitBoth(&.{ "config", "receive.denyCurrentBranch", "updateInstead" });
    try p.bothAt("/.git", &.{"main~1:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.bothAt("-linked", &.{"main:refs/heads/main"});
    try p.expectSameWorktrees("");
    try p.bothAt("", &.{"main:refs/heads/side"});
    try p.expectSameWorktrees("-linked");
}

test "updateInstead reaches the working tree that has the branch, in a repository only safe.directory lets open, that tree not named there" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testremote.commitsRepo(gpa, io, 0, 2);
    defer target.deinit();
    try target.setConfig(io, "receive.denyCurrentBranch", "updateInstead");
    try target.exec(io, &.{ "worktree", "add", "-q", "-b", "side", "linked", "HEAD~1" });
    const old = try target.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(old);
    const new = try target.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(new);
    const path = try target.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const normal = try safe.normalize(gpa, path);
    defer gpa.free(normal);
    const named = try gpa.print("safe.directory={s}", .{normal});
    defer gpa.free(named);
    const options: repo_mod.Repository.OpenOptions = .{ .discover = false, .ownership = .assume_different, .user_config = .{ .command = &.{named} } };
    {
        var linked = try target.dir.openDir(io, "linked", .{});
        defer linked.close(io);
        try testing.expectError(error.DubiousOwnership, repo_mod.Repository.open(gpa, io, linked, options));
    }
    var remote = try local.Remote.open(gpa, io, path, options);
    defer remote.deinit(io);
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    try pkt_line.print(&request.writer, "{s} {s} refs/heads/side\x00report-status\n", .{ old, new });
    try pkt_line.flush(&request.writer);
    // A pack of nothing: the server has the commit.
    const none = try testremote.gitInput(gpa, io, target.dir, &.{ "pack-objects", "--stdout", "-q" }, "");
    defer gpa.free(none);
    try request.writer.writeAll(none);
    const report = try answered(gpa, io, &remote, request.written());
    defer gpa.free(report);
    try testing.expect(std.mem.find(u8, report, "ok refs/heads/side\n") != null);
    const at = try target.line(io, &.{ "-C", "linked", "rev-parse", "HEAD" });
    defer gpa.free(at);
    try testing.expectEqualStrings(new, at);
    const changed = try testremote.gitInput(gpa, io, target.dir, &.{ "-C", "linked", "status", "--porcelain" }, "");
    defer gpa.free(changed);
    try testing.expectEqualStrings("", changed);
}

test "denyCurrentBranch=updateInstead compares and writes the working tree through its filters, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    const lower = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(lower);
    var p = try Pair.init(gpa, io, false, &.{
        .{ "receive.denyCurrentBranch", "updateInstead" },
        .{ "filter.up.clean", upper },
        .{ "filter.up.smudge", lower },
        .{ "filter.up.required", "true" },
    });
    defer p.deinit();
    try p.source.writeFile(io, ".gitattributes", "*.up filter=up\n");
    for ([_][2][]const u8{
        .{ "ONE\n", "one\n" },
        .{ "TWO\n", "two\n" },
    }) |text| {
        try p.source.writeFile(io, "a.up", text[0]);
        try p.source.exec(io, &.{ "add", "-A" });
        try p.source.exec(io, &.{ "commit", "-q", "-m", "filtered" });
        try p.both(&.{"main:refs/heads/main"});
        try p.expectSameWorktrees("");
        for ([_][]const u8{ p.theirs, p.ours }) |target| {
            var dir = try Io.Dir.cwd().openDir(io, target, .{});
            defer dir.close(io);
            const written = try dir.readFileAlloc(io, "a.up", gpa, .unlimited);
            defer gpa.free(written);
            try testing.expectEqualStrings(text[1], written);
        }
        // Written again as it was: only the clean filter says it is
        // unchanged.
        try p.fileBoth("a.up", text[1], 0o644);
    }
    // A change of its own refuses the next push.
    try p.fileBoth("a.up", "mine\n", 0o644);
    try p.source.writeFile(io, "a.up", "THREE\n");
    try p.source.exec(io, &.{ "commit", "-q", "-a", "-m", "filtered" });
    try p.both(&.{"main:refs/heads/main"});
    try p.expectSameWorktrees("");
}

test "a pack below receive.unpackLimit is stored loose and one at it kept, as git's unpack-objects and index-pack store them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{.{ "receive.unpackLimit", "10" }});
    defer p.deinit();
    // Two commits' objects, more than ten: kept as a pack.
    try p.both(&.{"main~1:refs/heads/main"});
    // One commit's eight: loose.
    try p.both(&.{"main:refs/heads/main"});
    // transfer.unpackLimit when receive.unpackLimit is unset.
    try p.gitBoth(&.{ "config", "--unset", "receive.unpackLimit" });
    try p.gitBoth(&.{ "config", "transfer.unpackLimit", "1" });
    try testremote.addCommits(gpa, io, &p.source, 3, 1);
    try p.both(&.{"main:refs/heads/main"});
}

test "a push kept waiting hears a keepalive every receive.keepAlive seconds, as git's receive-pack sends them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{.{ "receive.keepAlive", "1" }});
    defer p.deinit();
    try p.markBoth("slow", true, true);
    // Each push has a repository of its own, so all of them wait at once.
    const theirs_empty = try p.copyOfTarget(p.theirs, "-empty");
    defer gpa.free(theirs_empty);
    const ours_empty = try p.copyOfTarget(p.ours, "-empty");
    defer gpa.free(ours_empty);
    const source = try testremote.absolutePath(gpa, io, p.source.dir);
    defer gpa.free(source);
    try p.gitBoth(&.{ "fetch", "-q", source, "main:refs/heads/other" });
    const theirs_filled = try p.copyOfTarget(p.theirs, "-filled");
    defer gpa.free(theirs_filled);
    const ours_filled = try p.copyOfTarget(p.ours, "-filled");
    defer gpa.free(ours_filled);
    try p.gitBoth(&.{ "config", "receive.keepAlive", "0" });

    const Push = struct {
        target: []const u8,
        ours: bool,
        args: []const []const u8,
        kept_alive: bool,

        fn run(push: *const @This(), pair: *Pair) anyerror!usize {
            return pair.keepalives(push.target, push.ours, push.args);
        }
    };
    const pushes = [_]Push{
        // One with a pack, and one that only deletes.
        .{ .target = theirs_empty, .ours = false, .args = &.{"main:refs/heads/other"}, .kept_alive = true },
        .{ .target = ours_empty, .ours = true, .args = &.{"main:refs/heads/other"}, .kept_alive = true },
        .{ .target = theirs_filled, .ours = false, .args = &.{":refs/heads/other"}, .kept_alive = true },
        .{ .target = ours_filled, .ours = true, .args = &.{":refs/heads/other"}, .kept_alive = true },
        // `receive.keepAlive` is zero in these.
        .{ .target = p.theirs, .ours = false, .args = &.{"main:refs/heads/again"}, .kept_alive = false },
        .{ .target = p.ours, .ours = true, .args = &.{"main:refs/heads/again"}, .kept_alive = false },
    };
    var tasks: [pushes.len]Io.Future(anyerror!usize) = undefined;
    var started: usize = 0;
    defer for (tasks[0..started]) |*task| if (task.cancel(io)) |_| {} else |_| {};
    for (&pushes, &tasks) |*push, *task| {
        task.* = try io.concurrent(Push.run, .{ push, &p });
        started += 1;
    }
    var heard: [pushes.len]usize = undefined;
    for (&tasks, &heard) |*task, *count| count.* = try task.await(io);
    for (pushes, heard) |push, count| {
        errdefer std.debug.print("{s} {s}: {d} keepalives\n", .{ push.target, push.args[0], count });
        // A pre-receive of three seconds is two at least, from either
        // server; none at all when it is zero.
        try testing.expect(if (push.kept_alive) count >= 2 else count == 0);
    }
}

test "receive.updateServerInfo writes the dumb HTTP files after a push, as git's receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{ .{ "receive.updateServerInfo", "true" }, .{ "receive.unpackLimit", "1" } });
    defer p.deinit();
    try p.both(&.{ "main~1:refs/heads/main", "v1" });
    try p.both(&.{ "main:refs/heads/main", "main:refs/heads/side" });
    var files: [2][2][]u8 = undefined;
    for ([_][]const u8{ p.theirs, p.ours }, 0..) |target, i| {
        var dir = try Io.Dir.cwd().openDir(io, target, .{});
        defer dir.close(io);
        files[i][0] = try dir.readFileAlloc(io, "info/refs", gpa, .unlimited);
        files[i][1] = try dir.readFileAlloc(io, "objects/info/packs", gpa, .unlimited);
    }
    defer for (files) |pair| for (pair) |text| gpa.free(text);
    try testing.expectEqualStrings(files[0][0], files[1][0]);
    // The same packs, by number: their names are each repository's own.
    try expect.equal(std.mem.count(u8, files[0][1], "P pack-"), std.mem.count(u8, files[1][1], "P pack-"));
    try testing.expect(std.mem.count(u8, files[1][1], "P pack-") >= 1);
}

test "receive.autogc runs git's auto maintenance after a push, as git's receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{ .{ "receive.unpackLimit", "1" }, .{ "gc.autoPackLimit", "2" }, .{ "maintenance.autoDetach", "false" } });
    defer p.deinit();
    try p.both(&.{"main~2:refs/heads/main"});
    try p.both(&.{"main~1:refs/heads/main"});
    // Three packs, past the limit: gathered into one.
    try p.gitBoth(&.{ "config", "receive.autogc", "true" });
    try p.both(&.{ "main:refs/heads/main", "v1" });
    var dir = try Io.Dir.cwd().openDir(io, p.ours, .{});
    defer dir.close(io);
    const counted = try testremote.gitInputEnv(gpa, io, dir, &p.env, &.{ "count-objects", "-v" }, "", true);
    defer gpa.free(counted);
    try testing.expect(std.mem.find(u8, counted, "packs: 1\n") != null);
    // Detached in git, so only ours is looked at once it is done.
    try p.gitBoth(&.{ "config", "maintenance.autoDetach", "true" });
    try testremote.addCommits(gpa, io, &p.source, 3, 1);
    var pushed = try p.push(p.ours, true, &.{"main:refs/heads/main"});
    defer pushed.deinit(gpa);
    try testgit.expectEnd(pushed.term, pushed.stderr, &.{0});
    const again = try testremote.gitInputEnv(gpa, io, dir, &p.env, &.{ "count-objects", "-v" }, "", true);
    defer gpa.free(again);
    try testing.expect(std.mem.find(u8, again, "packs: 2\n") != null);
}

test "a push updating a symbolic ref and its target is taken once, or refused when the two disagree, as git's check_aliased_updates decides" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    try p.both(&.{ "main~2:refs/heads/main", "main~2:refs/heads/side" });
    try p.gitBoth(&.{ "symbolic-ref", "refs/heads/alias", "refs/heads/main" });
    // The same update through both names: once.
    try p.both(&.{ "main~1:refs/heads/main", "main~1:refs/heads/alias" });
    // Two updates that disagree: both refused, the rest taken.
    try p.both(&.{ "main:refs/heads/main", "main~2:refs/heads/alias", "main:refs/heads/side" });
    // The symbolic ref alone moves its target.
    try p.both(&.{"main:refs/heads/alias"});
    // A symbolic ref that leads round in a circle, which fsck would
    // refuse: the two pushes alone are compared, and it goes after.
    try p.gitBoth(&.{ "symbolic-ref", "refs/heads/loop-a", "refs/heads/loop-b" });
    try p.gitBoth(&.{ "symbolic-ref", "refs/heads/loop-b", "refs/heads/loop-a" });
    const args = [_][]const u8{ "main:refs/heads/loop-a", "main~1:refs/heads/side" };
    var theirs = try p.push(p.theirs, false, &args);
    defer theirs.deinit(gpa);
    var ours = try p.push(p.ours, true, &args);
    defer ours.deinit(gpa);
    try Pair.expectSamePush(&theirs, &ours, &args);
    try p.gitBoth(&.{ "update-ref", "--no-deref", "-d", "refs/heads/loop-a" });
    try p.gitBoth(&.{ "update-ref", "--no-deref", "-d", "refs/heads/loop-b" });
    try p.expectSame();
}

test "a push to a repository on this machine and a fetch back cross as they are written, and whole where no second task runs" {
    const gpa = testing.allocator;
    // A file far larger than the pipes between the two sides, which does
    // not compress.
    const noise = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(noise);
    var state: u64 = 0x2545f4914f6cdd1d;
    for (noise) |*b| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        b.* = @truncate(state);
    }
    for ([_]bool{ true, false }) |beside| {
        var threaded: Io.Threaded = .init(gpa, .{ .concurrent_limit = if (beside) .unlimited else .nothing });
        defer threaded.deinit();
        const io = threaded.io();
        var source = try testgit.Repo.init(gpa, io, &.{});
        defer source.deinit();
        try source.writeFile(io, "noise.bin", noise);
        try source.exec(io, &.{ "add", "noise.bin" });
        try source.exec(io, &.{ "commit", "-qm", "noise" });
        // No hooks: where no second task runs, none could.
        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        const target_path = try target.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(target_path);
        var repo = try repo_mod.Repository.open(gpa, io, source.dir, .{});
        defer repo.deinit(io);
        const who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
        var pushed = try push_mod.push(gpa, io, &repo, target_path, .{ .means = testnet.means(null), .hooks = null, .who = who, .refspecs = &.{"HEAD:refs/heads/main"} });
        defer pushed.deinit();
        try expect.equal(push_mod.RefResult.Status.ok, pushed.refs[0].status);
        try target.exec(io, &.{ "fsck", "--strict" });
        // And back, into a repository that has none of it.
        var empty = try testgit.Repo.init(gpa, io, &.{});
        defer empty.deinit();
        var back = try repo_mod.Repository.open(gpa, io, empty.dir, .{});
        defer back.deinit(io);
        var fetched = try fetch_mod.fetch(gpa, io, &back, target_path, .{ .means = testnet.means(null), .refspecs = &.{"refs/heads/main:refs/heads/fetched"}, .hooks = null, .who = who });
        defer fetched.deinit();
        const sent = try source.line(io, &.{ "rev-parse", "HEAD:noise.bin" });
        defer gpa.free(sent);
        const got = try empty.line(io, &.{ "rev-parse", "fetched:noise.bin" });
        defer gpa.free(got);
        try testing.expectEqualStrings(sent, got);
    }
}

test "the alternates' refs are shown as .have and fetched against as git's are, by core.alternateRefsCommand and core.alternateRefsPrefixes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    // A repository both borrow from, with branches and a tag of its own.
    const root = Io.Dir.path.dirname(p.ours).?;
    const lender = try gpa.print("{s}/lender.git", .{root});
    defer gpa.free(lender);
    var root_dir = try Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);
    const source_path = try p.source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(source_path);
    try p.git(root_dir, &.{ "clone", "-q", "--bare", source_path, lender });
    var lender_dir = try Io.Dir.cwd().openDir(io, lender, .{});
    defer lender_dir.close(io);
    try p.git(lender_dir, &.{ "branch", "keep/old", "main~2" });
    // It hides one of them, which a borrower is shown all the same, and
    // borrows from a third itself.
    try p.git(lender_dir, &.{ "config", "transfer.hideRefs", "refs/heads/keep" });
    const further = try gpa.print("{s}/further.git", .{root});
    defer gpa.free(further);
    try p.git(root_dir, &.{ "clone", "-q", "--bare", source_path, further });
    var further_dir = try Io.Dir.cwd().openDir(io, further, .{});
    defer further_dir.close(io);
    try p.git(further_dir, &.{ "branch", "keep/further", "main~1" });
    const further_objects = try gpa.print("{s}/objects\n", .{further});
    defer gpa.free(further_objects);
    try lender_dir.writeFile(io, .{ .sub_path = "objects/info/alternates", .data = further_objects });
    const objects = try gpa.print("{s}/objects\n", .{lender});
    defer gpa.free(objects);
    try p.fileBoth("objects/info/alternates", objects, 0o644);

    const Have = struct {
        fn lines(pair: *Pair, ours: bool) ![]u8 {
            var env = try pair.env.clone(pair.gpa);
            defer env.deinit();
            const argv: []const []const u8 = if (ours) &.{ pair.helper, "--advertise-refs", pair.ours } else &.{ "git", "receive-pack", "--advertise-refs", pair.theirs };
            var outcome = try program.run(pair.gpa, pair.io, .{ .environ = &env }, .{ .argv = argv }, .{});
            defer outcome.deinit(pair.gpa);
            try testgit.expectEnd(outcome.term, outcome.stderr, &.{0});
            var out: std.ArrayList(u8) = .empty;
            var it = std.mem.splitSequence(u8, outcome.stdout, " .have");
            _ = it.next();
            var count: usize = 0;
            while (it.next()) |_| count += 1;
            try out.print(pair.gpa, "{d} .have\n", .{count});
            var lines_it = std.mem.tokenizeScalar(u8, outcome.stdout, '\n');
            while (lines_it.next()) |line| if (std.mem.endsWith(u8, line, " .have") and line.len > 46) try out.print(pair.gpa, "{s}\n", .{line[4..]});
            return out.toOwnedSlice(pair.gpa);
        }
    };
    const settings = [_][]const []const u8{
        &.{},
        &.{ "core.alternateRefsPrefixes", "refs/heads/keep refs/tags" },
        &.{ "core.alternateRefsCommand", "git --git-dir=\"$1\" for-each-ref --format=\"%(objectname)\" refs/heads/keep" },
    };
    for (settings) |setting| {
        if (setting.len != 0) try p.gitBoth(&.{ "config", setting[0], setting[1] });
        const theirs = try Have.lines(&p, false);
        defer gpa.free(theirs);
        const ours = try Have.lines(&p, true);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        testing.expect(!std.mem.startsWith(u8, ours, "0 .have")) catch |err| {
            std.debug.print("setting {d}: theirs {s} ours {s}\n", .{ setting.len, theirs, ours });
            return err;
        };
        if (setting.len != 0) try p.gitBoth(&.{ "config", "--unset", setting[0] });
    }

    // A fetch into a repository whose alternate holds it all: nothing comes.
    for ([_]bool{ false, true }) |ours| {
        const name = try gpa.print("{s}/borrower-{s}", .{ root, if (ours) "relic" else "git" });
        defer gpa.free(name);
        try p.git(root_dir, &.{ "init", "-q", "--bare", name });
        var dir = try Io.Dir.cwd().openDir(io, name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "objects/info/alternates", .data = objects });
        if (ours) {
            var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
            defer repo.deinit(io);
            const who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
            var fetched = try fetch_mod.fetch(gpa, io, &repo, source_path, .{ .refspecs = &.{"refs/heads/main:refs/heads/main"}, .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &p.env }, .network = &testnet.network } });
            fetched.deinit();
        } else try p.git(dir, &.{ "fetch", "-q", source_path, "refs/heads/main:refs/heads/main" });
        const counted = try testremote.gitInputEnv(gpa, io, dir, &p.env, &.{ "count-objects", "-v" }, "", true);
        defer gpa.free(counted);
        try testing.expect(std.mem.startsWith(u8, counted, "count: 0\n"));
        try testing.expect(std.mem.find(u8, counted, "\nin-pack: 0\n") != null);
    }

    // An alternate whose refs do not read offers none, and a fetch goes on
    // without it.
    try lender_dir.writeFile(io, .{ .sub_path = "packed-refs", .data = "no line of it\n" });
    var dir = try Io.Dir.cwd().openDir(io, p.ours, .{});
    defer dir.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    try p.git(dir, &.{ "fetch", "-q", source_path, "refs/heads/main:refs/heads/by-git" });
    const who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    var fetched = try fetch_mod.fetch(gpa, io, &repo, source_path, .{ .refspecs = &.{"refs/heads/main:refs/heads/by-relic"}, .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &p.env }, .network = &testnet.network } });
    fetched.deinit();
}

test "a push from a shallow repository leaves the server's boundary where it is when the history below it is there, as git's receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "false", "true" }) |allowed| {
        var p = try Pair.init(gpa, io, true, &.{.{ "receive.shallowUpdate", allowed }});
        defer p.deinit();
        try p.both(&.{"main:refs/heads/main"});
        try p.cutSource("main");
        try testremote.addCommits(gpa, io, &p.source, 3, 1);
        // A new commit, and a branch at the commit the source's history
        // ends at, whose history the server has.
        try p.both(&.{ "main:refs/heads/main", "main~1:refs/heads/base" });
        try p.expectSameBoundary();
        // The same commit where no ref of the server's reaches it.
        try p.gitBoth(&.{ "update-ref", "refs/heads/main", "main~2" });
        try p.gitBoth(&.{ "update-ref", "-d", "refs/heads/base" });
        try p.both(&.{"main~1:refs/heads/again"});
        try p.expectSameBoundary();
    }
}

test "a boundary is not taken where a ref written since the push came reaches it" {
    // git's receive-pack asks its refs as it first read them, so relic is
    // held to the history alone here.
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{.{ "receive.shallowUpdate", "true" }});
    defer p.deinit();
    try p.both(&.{"main:refs/heads/main"});
    try p.cutSource("main");
    const edge = try p.source.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(edge);
    // No ref of the server's reaches the commit until its hook writes one.
    try p.gitBoth(&.{ "update-ref", "refs/heads/main", "main~1" });
    const hook = try gpa.print("#!/bin/sh\ngit update-ref refs/heads/beside {s}\n", .{edge});
    defer gpa.free(hook);
    try p.fileBoth("hooks/update", hook, 0o755);
    var pushed = try p.push(p.ours, true, &.{"main:refs/heads/again"});
    defer pushed.deinit(gpa);
    try testgit.expectEnd(pushed.term, pushed.stderr, &.{0});
    var ours = try Io.Dir.cwd().openDir(io, p.ours, .{});
    defer ours.close(io);
    try expect.failure(error.FileNotFound, ours.access(io, "shallow", .{}));
    const counted = try testremote.gitInputEnv(gpa, io, ours, &p.env, &.{ "rev-list", "--count", "refs/heads/again" }, "", true);
    defer gpa.free(counted);
    try testing.expectEqualStrings("3", std.mem.trimEnd(u8, counted, "\r\n"));
}

test "receive.shallowUpdate takes the boundary a push brings with its refs, and without it the push is refused in git's words" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "false", "true" }) |allowed| {
        var p = try Pair.init(gpa, io, true, &.{.{ "receive.shallowUpdate", allowed }});
        defer p.deinit();
        try p.cutSource("main~1");
        try p.both(&.{"main:refs/heads/main"});
        try p.expectSameBoundary();
        // The history goes on from there.
        try testremote.addCommits(gpa, io, &p.source, 3, 1);
        try p.both(&.{"main:refs/heads/main"});
        try p.expectSameBoundary();
    }
}

test "a shallow repository takes a new branch at a commit it has, as git's receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var p = try Pair.init(gpa, io, true, &.{});
    defer p.deinit();
    try p.both(&.{"main:refs/heads/main"});
    const edge = try p.source.line(io, &.{ "rev-parse", "main~1" });
    defer gpa.free(edge);
    const boundary = try gpa.print("{s}\n", .{edge});
    defer gpa.free(boundary);
    // The history below the boundary gone, as it never came.
    try p.fileBoth("shallow", boundary, 0o644);
    try p.gitBoth(&.{ "gc", "-q", "--prune=now" });
    try p.both(&.{ "main:refs/heads/copy", "main~1:refs/heads/edge" });
    try p.expectSameBoundary();
}

/// One request answered by relic's receive-pack for `remote`, its report
/// the caller's.
fn answered(gpa: Allocator, io: Io, remote: *local.Remote, request: []const u8) ![]u8 {
    const who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    var server: receive_pack.Server = try .init(gpa, io, remote, .v0, .{ .stateless = true, .who = who, .programs = null });
    defer server.deinit();
    var fixed: Io.Reader = .fixed(request);
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try server.serveRequest(&out.writer, &in.interface);
    return out.toOwnedSlice();
}

test "a request that ends before its commands do is refused whole, and one that never begins asks for nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testremote.commitsRepo(gpa, io, 0, 1);
    defer target.deinit();
    try target.exec(io, &.{ "branch", "a" });
    try target.exec(io, &.{ "branch", "b" });
    const tip = try target.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    const path = try target.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    for ([_][]const u8{ "report-status", "report-status atomic" }) |capabilities| {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/a\x00{s}\n", .{ tip, zero, capabilities });
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/b\n", .{ tip, zero });
        try pkt_line.flush(&request.writer);
        const whole = request.written();
        for (1..whole.len) |end| try expect.failure(error.ProtocolError, answered(gpa, io, &remote, whole[0..end]));
        const nothing = try answered(gpa, io, &remote, "");
        defer gpa.free(nothing);
        try testing.expectEqualStrings("", nothing);
        const listed = try target.line(io, &.{ "for-each-ref", "--format=%(refname)", "refs/heads" });
        defer gpa.free(listed);
        try testing.expectEqualStrings("refs/heads/a\nrefs/heads/b\nrefs/heads/main", listed);
    }
}

test "a push whose refs moved and may not outlast a power cut is answered ok, with a warning" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        if (format == .reftable) break;
    } else return error.SkipZigTest;
    var fixture = try testgit.Repo.init(gpa, io, testgit.RefFormat.reftable.initArgs());
    defer fixture.deinit();
    try fixture.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    for ([_][]const u8{ "a", "b" }) |name| try fixture.exec(io, &.{ "branch", name });
    const tip = try fixture.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    for ([_][]const u8{ "report-status side-band-64k", "report-status side-band-64k atomic" }) |capabilities| {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/a\x00{s}\n", .{ tip, zero, capabilities });
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/b\n", .{ tip, zero });
        try pkt_line.flush(&request.writer);
        // Each sync of a directory fails in turn, until there is none left.
        var warned: usize = 0;
        var nth: u32 = 1;
        while (nth < 50) : (nth += 1) {
            errdefer std.debug.print("{s}, directory sync {d}\n", .{ capabilities, nth });
            var target = try testgit.Repo.copyOf(gpa, io, &fixture);
            defer target.deinit();
            const path = try target.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(path);
            const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, nth, seam.io_error)};
            const h = try seam.Seam.create(gpa, io, .{ .plan = &failed });
            defer h.destroy();
            var remote = try local.Remote.open(gpa, h.io(), path, .{});
            defer remote.deinit(h.io());
            const report = try answered(gpa, h.io(), &remote, request.written());
            defer gpa.free(report);
            const warning = std.mem.find(u8, report, "may not outlast a power cut") != null;
            const listed = try target.line(io, &.{ "for-each-ref", "--format=%(refname)", "refs/heads" });
            defer gpa.free(listed);
            const moved = std.mem.eql(u8, listed, "refs/heads/main");
            for ([_][]const u8{ "ok refs/heads/a\n", "ok refs/heads/b\n" }) |ok| try expect.equal(moved, std.mem.find(u8, report, ok) != null);
            if (warning) try testing.expect(moved);
            warned += @intFromBool(warning);
            if (h.count(.sync_dir) >= nth) continue;
            try testing.expect(moved and !warning);
            break;
        } else return error.TestUnexpectedResult;
        try testing.expect(warned > 0);
    }
}

test "a push onto objects no ref names is refused when anything below them is missing, as git's receive-pack refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testremote.commitsRepo(gpa, io, 0, 3);
    defer source.deinit();
    var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer target.deinit();
    const path = try target.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    try source.exec(io, &.{ "push", "-q", path, "main~2:refs/heads/main" });
    // What a refused push leaves behind: a commit and its tree, and not
    // what the tree names.
    for ([_][2][]const u8{ .{ "main~1^{tree}", "tree" }, .{ "main~1", "commit" } }) |left| {
        const bytes = try source.run(io, &.{ "cat-file", left[1], left[0] });
        defer gpa.free(bytes);
        const name = try target.runInput(io, &.{ "hash-object", "-w", "--literally", "--stdin", "-t", left[1] }, bytes);
        gpa.free(name);
    }
    const broken = try source.line(io, &.{ "rev-parse", "main~1" });
    defer gpa.free(broken);
    const tip = try source.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(tip);
    // The newest commit with everything its own tree names, so that only
    // what its parent names is wanting.
    const listed = try source.run(io, &.{ "rev-list", "--objects", "--no-object-names", "--no-walk", "main" });
    defer gpa.free(listed);
    const packed_objects = try source.runInput(io, &.{ "pack-objects", "-q", "--stdout" }, listed);
    defer gpa.free(packed_objects);
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    try pkt_line.print(&request.writer, "{s} {s} refs/heads/onto\x00report-status\n", .{ zero, tip });
    try pkt_line.print(&request.writer, "{s} {s} refs/heads/broken\n", .{ zero, broken });
    try pkt_line.flush(&request.writer);
    try request.writer.writeAll(packed_objects);

    const theirs = try target.runInput(io, &.{ "receive-pack", "--stateless-rpc", "." }, request.written());
    defer gpa.free(theirs);
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    const ours = try answered(gpa, io, &remote, request.written());
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
    try testing.expect(std.mem.find(u8, ours, "ng refs/heads/broken missing necessary objects\n") != null);
    try testing.expect(std.mem.find(u8, ours, "ng refs/heads/onto missing necessary objects\n") != null);
    const refs = try target.line(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer gpa.free(refs);
    try testing.expectEqualStrings("refs/heads/main", refs);
}

test "a ref that cannot be is refused on its own, and the rest of the push reported, as git's receive-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twins = [2]testgit.Repo{ try testremote.commitsRepo(gpa, io, 0, 1), undefined };
    defer twins[0].deinit();
    twins[1] = try testgit.Repo.copyOf(gpa, io, &twins[0]);
    defer twins[1].deinit();
    const tip = try twins[0].line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    const nothing_new = "PACK\x00\x00\x00\x02\x00\x00\x00\x00";
    var checksum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(nothing_new, &checksum, .{});
    const path = try twins[1].dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/a..b\x00report-status\n", .{ zero, tip });
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/fine\n", .{ zero, tip });
        try pkt_line.flush(&request.writer);
        try request.writer.writeAll(nothing_new);
        try request.writer.writeAll(&checksum);
        const theirs = try twins[0].runInput(io, &.{ "receive-pack", "--stateless-rpc", "." }, request.written());
        defer gpa.free(theirs);
        const ours = try answered(gpa, io, &remote, request.written());
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        try testing.expect(std.mem.find(u8, ours, "ng refs/heads/a..b funny refname\n") != null);
        try testing.expect(std.mem.find(u8, ours, "ok refs/heads/fine\n") != null);
    }
    // One whose file holds nothing, as a power cut leaves it, and one too
    // long for a file: each push hears why.
    try twins[1].writeFile(io, ".git/refs/heads/hollow", "");
    for ([_][]const u8{ "hollow", "n" ++ &@as([299]u8, @splat('n')) }) |name| {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/{s}\x00report-status\n", .{ zero, tip, name });
        try pkt_line.flush(&request.writer);
        try request.writer.writeAll(nothing_new);
        try request.writer.writeAll(&checksum);
        const ours = try answered(gpa, io, &remote, request.written());
        defer gpa.free(ours);
        try testing.expect(std.mem.find(u8, ours, "unpack ok\n") != null);
        const refused = try gpa.print("ng refs/heads/{s} ", .{name});
        defer gpa.free(refused);
        try testing.expect(std.mem.find(u8, ours, refused) != null);
    }
}

/// A repository whose `main` is `commits` commits long, a day apart, each
/// object loose.
fn longHistory(gpa: Allocator, io: Io, commits: usize) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{"--bare"});
    errdefer repo.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (1..commits + 1) |mark| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter C <c@example.com> {d} +0000\ndata 0\n", .{ mark, 1_600_000_000 + mark * 86400 });
        if (mark > 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
        try stream.print(gpa, "M 100644 inline file\ndata 4\n{d:0>4}\n\n", .{mark});
    }
    try stream.appendSlice(gpa, "done\n");
    const out = try testremote.gitInput(gpa, io, repo.dir, &.{ "-c", "fastimport.unpackLimit=100000", "fast-import", "--quiet", "--done" }, stream.items);
    gpa.free(out);
    return repo;
}

test "a push of commits the repository's refs reach opens no more files over a long history than over a short one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var opened: [2]u64 = undefined;
    for ([_]usize{ 20, 200 }, &opened) |commits, *count| {
        var target = try longHistory(gpa, io, commits);
        defer target.deinit();
        // The maintenance after a push writes a commit-graph for a hundred
        // commits and more, as git's does.
        try target.setConfig(io, "receive.autogc", "false");
        const tip = try target.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(tip);
        const below = try target.line(io, &.{ "rev-parse", "main~3" });
        defer gpa.free(below);
        const path = try target.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        // The new names, and the pack of no objects that goes with them.
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/at-tip\x00report-status\n", .{ zero, tip });
        try pkt_line.print(&request.writer, "{s} {s} refs/heads/below\n", .{ zero, below });
        try pkt_line.flush(&request.writer);
        const header = "PACK\x00\x00\x00\x02\x00\x00\x00\x00";
        var checksum: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(header, &checksum, .{});
        try request.writer.writeAll(header);
        try request.writer.writeAll(&checksum);

        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        var remote = try local.Remote.open(gpa, faults.io(), path, .{});
        defer remote.deinit(io);
        faults.reset();
        const report = try answered(gpa, faults.io(), &remote, request.written());
        defer gpa.free(report);
        count.* = faults.count(.dirOpenFile);
        try testing.expect(std.mem.find(u8, report, "ok refs/heads/at-tip\n") != null);
        try testing.expect(std.mem.find(u8, report, "ok refs/heads/below\n") != null);
    }
    // One history is longer than the other by 180 commits of three objects.
    try testing.expect(opened[1] <= opened[0] + 10);
}
