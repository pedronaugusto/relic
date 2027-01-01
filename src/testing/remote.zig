//! Test-only: the remotes the suite starts for itself.
//!
//! No test reaches a network it did not make. A remote here is git's own
//! programs on this machine: `git http-backend` behind an HTTP server the
//! test listens with on 127.0.0.1, `git-upload-pack` and `git-receive-pack`
//! behind a stand-in for `ssh` that ignores the host, and git fed on its
//! standard input when a fixture needs a pack made to order. The library
//! reaches all of them through the same code a real remote meets.

const std = @import("std");
const testing_io = @import("io.zig");
const expect = @import("shakedown").expect;
const warp = @import("warp");
const shakedown = @import("shakedown");
const suite = @import("helpers.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const core = @import("relic_core");
const program = core.process.program;
const testgit = @import("git.zig");
const uplink = @import("uplink");

/// The environment a program started by a test sees: the test's own `PATH`
/// and what Windows needs (`testgit.keepSystemVariables`), isolated as
/// `testgit.isolate` isolates git, and nothing else.
pub fn environ(gpa: Allocator) !Environ.Map {
    var map: Environ.Map = .init(gpa);
    errdefer map.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try map.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &map);
    try testgit.isolate(&map, testgit.no_home);
    return map;
}

/// Run `git` in `dir` with `input` on its standard input and the fixture
/// settings in front of `args`. The output is the caller's; a non-zero exit
/// is `error.GitFailed`, with git's diagnostics printed.
pub fn gitInput(gpa: Allocator, io: Io, dir: Io.Dir, args: []const []const u8, input: []const u8) ![]u8 {
    try testgit.requireGit(gpa, io);
    var env = try environ(gpa);
    defer env.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, &testgit.default_settings);
    try argv.appendSlice(gpa, args);
    var outcome = try program.run(gpa, io, .{ .environ = &env }, .{
        .argv = argv.items,
        .cwd = .{ .dir = .of(dir) },
    }, .{
        .input = input,
    });
    defer gpa.free(outcome.stderr);
    if (!outcome.succeeded()) {
        std.debug.print("git {s} failed:\n{s}\n", .{ args[0], outcome.stderr });
        gpa.free(outcome.stdout);
        return error.GitFailed;
    }
    return outcome.stdout;
}

/// `gitInput` with the environment the caller gives rather than the
/// suite's own. A failure is reported only when `report` says so.
pub fn gitInputEnv(gpa: Allocator, io: Io, dir: Io.Dir, env: *const Environ.Map, args: []const []const u8, input: []const u8, report: bool) ![]u8 {
    return gitInputSettings(gpa, io, dir, env, &testgit.default_settings, args, input, report);
}

/// `gitInputEnv` with `settings` as its `-c` pairs in place of
/// `testgit.default_settings`: `testgit.settings_with_hooks` for a git
/// that runs the repository's hooks.
pub fn gitInputSettings(gpa: Allocator, io: Io, dir: Io.Dir, env: *const Environ.Map, settings: []const []const u8, args: []const []const u8, input: []const u8, report: bool) ![]u8 {
    return gitInputWithin(gpa, io, dir, env, settings, args, .{ .input = input, .report = report });
}

pub const GitRun = struct {
    input: []const u8 = "",
    report: bool,
    /// A git still running then is ended, and is `error.Timeout`.
    timeout: Io.Timeout = .none,
};

/// `gitInputSettings`, its last two arguments and a bound in `run`.
pub fn gitInputWithin(gpa: Allocator, io: Io, dir: Io.Dir, env: *const Environ.Map, settings: []const []const u8, args: []const []const u8, run: GitRun) ![]u8 {
    try testgit.requireGit(gpa, io);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, settings);
    try argv.appendSlice(gpa, args);
    var outcome = try program.run(gpa, io, .{ .environ = env }, .{
        .argv = argv.items,
        .cwd = .{ .dir = .of(dir) },
    }, .{
        .input = run.input,
        .timeout = run.timeout,
    });
    defer gpa.free(outcome.stderr);
    if (!outcome.succeeded()) {
        if (run.report) std.debug.print("git {s} failed:\n{s}\n", .{ args[0], outcome.stderr });
        gpa.free(outcome.stdout);
        return error.GitFailed;
    }
    return outcome.stdout;
}

/// Run `git` in `dir` as `gitInputEnv` does, with no input: null where it
/// succeeds, else what it said on its standard error, the caller's. For a
/// comparison whose oracle may refuse for a reason of its own build, which
/// the test names by git's words rather than taking any failure for it.
pub fn gitFailure(gpa: Allocator, io: Io, dir: Io.Dir, env: *const Environ.Map, args: []const []const u8) !?[]u8 {
    try testgit.requireGit(gpa, io);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, &testgit.default_settings);
    try argv.appendSlice(gpa, args);
    var outcome = try program.run(gpa, io, .{ .environ = env }, .{
        .argv = argv.items,
        .cwd = .{ .dir = .of(dir) },
    }, .{});
    gpa.free(outcome.stdout);
    if (outcome.succeeded()) {
        gpa.free(outcome.stderr);
        return null;
    }
    return outcome.stderr;
}

/// The absolute path of `dir`. The result is the caller's.
pub fn absolutePath(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    const path = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    return gpa.dupe(u8, path);
}

/// A history in a real repository, for a remote to be fetched from: files
/// that change a little each commit, a directory, a branch, a lightweight
/// tag and annotated tags, one of them on a commit below a tip. A copy of
/// the one git built for the first caller asking for as many commits: the
/// isolated environment fixes every date, so building it again makes the
/// same repository, a process of git's for each step.
pub fn historyRepo(gpa: Allocator, io: Io, commits: usize) !testgit.Repo {
    return testgit.Repo.copyOf(gpa, io, try builtHistory(io, commits));
}

/// Fail each read of a file that `peel(io, repo, oid)` makes on its way from
/// an annotated tag to the commit it names, one run per read and each with a
/// repository just opened, and expect every run to give that failure back.
pub fn everyPeelFails(gpa: Allocator, io: Io, comptime peel: anytype) !void {
    var git = try historyRepo(gpa, io, 1);
    defer git.deinit();
    const text = try git.line(io, &.{ "rev-parse", "v1" });
    defer gpa.free(text);
    const tag = try core.hash.Oid.parse(.sha1, text);
    var n: u32 = 1;
    while (true) : (n += 1) {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = n } }, .fault = .{ .fail = error.InputOutput }, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        var repo = try core.repo.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const result = peel(faults.io(), &repo, tag);
        if (faults.fired().len == 0) {
            _ = try result;
            break;
        }
        try expect.failure(error.InputOutput, result);
    }
    // The tag's header, its body and the commit's header at the least.
    try std.testing.expect(n > 3);
}

/// The histories `historyRepo` built, by their count of commits, kept for
/// the test process on the page allocator, past every test's leak check.
/// Tests run one at a time in it.
var built_histories: std.ArrayList(struct { commits: usize, repo: testgit.Repo }) = .empty;

fn builtHistory(io: Io, commits: usize) !*const testgit.Repo {
    for (built_histories.items) |*built| if (built.commits == commits) return &built.repo;
    const gpa = std.heap.page_allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try addCommits(gpa, io, &repo, 0, commits);
    try repo.exec(io, &.{ "tag", "light" });
    try repo.exec(io, &.{ "tag", "-a", "v1", "-m", "version one" });
    if (commits > 1) {
        try repo.exec(io, &.{ "tag", "-a", "old", "-m", "an old one", "HEAD~1" });
        try repo.exec(io, &.{ "branch", "side", "HEAD~1" });
    }
    try built_histories.append(gpa, .{ .commits = commits, .repo = repo });
    return &built_histories.items[built_histories.items.len - 1].repo;
}

/// A new repository holding `count` commits of `addCommits`, numbered from
/// `first`: a copy of the one git built for the first caller asking for
/// the same, as `historyRepo` is.
pub fn commitsRepo(gpa: Allocator, io: Io, first: usize, count: usize) !testgit.Repo {
    for (built_commits.items) |*built| if (built.first == first and built.count == count) return testgit.Repo.copyOf(gpa, io, &built.repo);
    const page = std.heap.page_allocator;
    var repo = try testgit.Repo.init(page, io, &.{});
    errdefer repo.deinit();
    try addCommits(page, io, &repo, first, count);
    try built_commits.append(page, .{ .first = first, .count = count, .repo = repo });
    return testgit.Repo.copyOf(gpa, io, &built_commits.items[built_commits.items.len - 1].repo);
}

var built_commits: std.ArrayList(struct { first: usize, count: usize, repo: testgit.Repo }) = .empty;

/// Add `count` commits to `repo`'s current branch, numbered from `first`.
pub fn addCommits(gpa: Allocator, io: Io, repo: *testgit.Repo, first: usize, count: usize) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..40) |line| try text.print(gpa, "line {d} of a file that is long enough to delta well\n", .{line});
    for (first..first + count) |i| {
        try text.print(gpa, "change {d}\n", .{i});
        try repo.writeFile(io, "src/a.txt", text.items);
        try repo.writeFile(io, "docs/b.md", text.items[0 .. text.items.len / 2]);
        var name_buf: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&name_buf, "files/{d}.txt", .{i}), "new\n");
        try repo.exec(io, &.{ "add", "-A" });
        var msg_buf: [32]u8 = undefined;
        try repo.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&msg_buf, "commit {d}", .{i}) });
    }
}

/// Write a native stand-in for `ssh` into `dir` and return its absolute path.
/// It logs the arguments, answers OpenSSH's `-G` probe, ignores the host,
/// and runs the remote command here with the same standard streams. Git and
/// relic use the same copy.
pub fn fakeSsh(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    const name = if (builtin.target.os.tag == .windows) "fake-ssh.exe" else "fake-ssh";
    try Io.Dir.cwd().copyFile(suite.path(.fake_ssh_helper), dir, name, io, .{});
    if (builtin.target.os.tag != .windows) {
        const file = try dir.openFile(io, name, .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }
    const base = try absolutePath(gpa, io, dir);
    defer gpa.free(base);
    const path = try gpa.print("{s}/{s}", .{ base, name });
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

/// Install the native SSH stand-in and record every byte sent to it in
/// `sent` beside the executable.
pub fn capturingSsh(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    const path = try fakeSsh(gpa, io, dir);
    errdefer gpa.free(path);
    const base = try absolutePath(gpa, io, dir);
    defer gpa.free(base);
    const sent = try std.Io.Dir.path.join(gpa, &.{ base, "sent" });
    defer gpa.free(sent);
    const sidecar = try gpa.print("{s}.capture", .{path});
    defer gpa.free(sidecar);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sidecar, .data = sent });
    return path;
}

/// An HTTP server on 127.0.0.1 that hands every request to
/// `git http-backend` as a CGI program, which is git's own smart HTTP
/// server. Connections are served independently so an idle client cannot
/// hold up another.
pub const HttpServer = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    /// `GIT_PROJECT_ROOT`: the directory the URL's path is taken under.
    root: []u8,
    env: Environ.Map,
    options: HttpOptions,
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    /// One line per request: `<method> <target> <auth>`, where `<auth>` is
    /// `auth` when an `Authorization` header came and `-` when not.
    log: std.ArrayList(u8) = .empty,
    log_mutex: Io.Mutex = .init,
    /// How many connections were accepted.
    connections: u32 = 0,
    /// How many connections were closed under a request (`hang_up`).
    hung_up: u32 = 0,
    /// How many 429s were sent.
    rate_limited: u32 = 0,
    /// The repository whose next `times` requests for `info/refs` are
    /// answered 500, as a server that fails a clone; `failFirst` sets it.
    failing: struct { repository: []const u8 = "", times: u32 = 0 } = .{},
    /// How many requests are being answered, and the most there were at
    /// once since `mostAtOnce` was last asked.
    busy: u32 = 0,
    most_busy: u32 = 0,
    /// One line per request that carried a `Cookie`: its value.
    cookies: std.ArrayList(u8) = .empty,

    /// How the server behaves.
    pub const HttpOptions = struct {
        /// Answer 401 unless the request carries this user and password.
        basic_auth: ?struct { user: []const u8, password: []const u8 } = null,
        /// Under `basic_auth`, let anyone `GET` and hold only a `POST` to
        /// it, as a server set up to ask at the service does.
        post_auth_only: bool = false,
        /// Also accept `Authorization: Bearer <token>`, and offer it in the
        /// 401's challenges after `Basic`.
        bearer: ?[]const u8 = null,
        /// The `text/plain` body of a 401, as a forge explains a refusal.
        refusal_text: ?[]const u8 = null,
        /// Keep a connection open for the next request, as a web server
        /// does; off, every answer closes it.
        keep_alive: bool = false,
        /// Under `keep_alive`, close the first connection a second request
        /// comes on, and answer nothing.
        hang_up: enum {
            never,
            /// As a server does whose wait for it had just run out.
            at_once,
            /// The request is carried out first: its answer is lost.
            carried_out,
        } = .never,
        /// Serve upload-pack with this program — relic's own — as git's
        /// HTTP backend runs one, rather than with `git http-backend`.
        upload_pack: ?[]const u8 = null,
        /// Pass the client's `Git-Protocol` header to git. Off, git answers
        /// in v0 whatever the client asks.
        protocol_v2: bool = true,
        /// Answer a `GET` of `/moved/<rest>` with a redirect to `/<rest>`.
        redirect: bool = false,
        /// Where that redirect leads instead: `<redirect_to>/<rest>`, a
        /// whole URL, another server's.
        redirect_to: ?[]const u8 = null,
        /// Answer the first `times` requests for `info/refs` with 429, and
        /// this `Retry-After` when there is one.
        rate_limit: ?struct { times: u32, retry_after: ?[]const u8 = null } = null,
        /// Send this `Set-Cookie` with every answer of git's backend.
        set_cookie: ?[]const u8 = null,
        /// Send git's backend's content types in capitals and with a
        /// `charset`, as a framework in front of it may.
        loose_content_type: bool = false,
        /// Wait this long before answering a `POST`, as a server that has
        /// stopped sending does.
        stall: ?Io.Duration = null,
        /// Answer a `GET` of `/files/<rest>` with the file `<rest>` under
        /// the root, as a web server serves a bundle; 404 when there is none.
        files: bool = false,
        /// Answer as a static file host does, git's dumb protocol: the query
        /// string is dropped, so git's backend answers `info/refs` with the
        /// plain listing and `objects/info/packs` with the packs it finds,
        /// and the files a host serves as they are on its disk (HEAD, loose
        /// objects, packs and their indexes, the alternates) are read here,
        /// as such a host reads them, for no process start.
        static: bool = false,
        /// Under `static`, every file from git's backend too, a process a
        /// request, so requests overlap as long as they do on a slow host:
        /// for a test of how many a client makes at once.
        static_backend: bool = false,
        /// Under `static`, answer this for a file that is not there, and for
        /// `HEAD` though it is, as a bucket does that says nothing of what
        /// it does not show; `null` is a plain host's 404, `HEAD` served.
        absent: ?std.http.Status = null,
        /// Under `static`, `objects/info/packs` is the file on the disk,
        /// as `git update-server-info` or a test left it.
        stored_packs: bool = false,
        /// Answer a `GET` under a repository's `objects/` with a redirect
        /// to the same file under `/files/`, as a host that moved its
        /// objects does: every request after the first is redirected.
        /// `redirect_to` names another server for them, too.
        redirect_objects: bool = false,
    };

    /// Listen on an ephemeral port and serve the repositories under `root`.
    pub fn start(gpa: Allocator, io: Io, root: Io.Dir, options: HttpOptions) !*HttpServer {
        try testgit.requireGit(gpa, io);
        const s = try gpa.create(HttpServer);
        errdefer gpa.destroy(s);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        var env = try environ(gpa);
        errdefer env.deinit();
        const root_path = try absolutePath(gpa, io, root);
        errdefer gpa.free(root_path);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .root = root_path,
            .env = env,
            .options = options,
        };
        s.task = io.concurrent(serve, .{s}) catch return error.SkipZigTest;
        return s;
    }

    /// Stop serving and release everything.
    pub fn stop(s: *HttpServer) void {
        const io = s.io;
        s.stopping.store(true, .release);
        s.task.cancel(io);
        s.listener.deinit(io);
        s.handlers.cancel(io);
        s.env.deinit();
        s.gpa.free(s.root);
        s.log.deinit(s.gpa);
        s.cookies.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    /// `http://127.0.0.1:<port>/<path>`. The result is the caller's.
    pub fn url(s: *const HttpServer, gpa: Allocator, path: []const u8) ![]u8 {
        return gpa.print("http://127.0.0.1:{d}/{s}", .{ s.port, path });
    }

    /// The requests seen so far, one per line. The result is the caller's.
    pub fn requests(s: *HttpServer, gpa: Allocator) ![]u8 {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        return gpa.dupe(u8, s.log.items);
    }

    /// The `Cookie` values requests carried, one per line. The result is
    /// the caller's.
    pub fn cookiesSeen(s: *HttpServer, gpa: Allocator) ![]u8 {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        return gpa.dupe(u8, s.cookies.items);
    }

    /// The most requests answered at once since the last call.
    pub fn mostAtOnce(s: *HttpServer) u32 {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        defer s.most_busy = s.busy;
        return s.most_busy;
    }

    fn answering(s: *HttpServer, by: enum { one_more, one_fewer }) void {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        switch (by) {
            .one_more => {
                s.busy += 1;
                s.most_busy = @max(s.most_busy, s.busy);
            },
            .one_fewer => s.busy -= 1,
        }
    }

    pub fn connectionCount(s: *HttpServer) u32 {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        return s.connections;
    }

    fn hangsUp(s: *HttpServer) bool {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        if (s.options.hang_up == .never or s.hung_up != 0) return false;
        s.hung_up += 1;
        return true;
    }

    fn serve(s: *HttpServer) void {
        while (!s.stopping.load(.acquire)) {
            const stream = testing_io.accept(&s.listener, s.io) orelse return;
            if (s.stopping.load(.acquire)) return stream.close(s.io);
            s.handlers.concurrent(s.io, serveConnection, .{ s, stream }) catch stream.close(s.io);
        }
    }

    fn serveConnection(s: *HttpServer, stream: Io.net.Stream) void {
        defer stream.close(s.io);
        s.handle(stream) catch {};
    }

    fn handle(s: *HttpServer, stream: Io.net.Stream) !void {
        const io = s.io;
        var read_buffer: [64 * 1024]u8 = undefined;
        var write_buffer: [64 * 1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        {
            s.log_mutex.lockUncancelable(io);
            defer s.log_mutex.unlock(io);
            s.connections += 1;
        }
        var kept = false;
        while (true) : (kept = true) {
            var request = server.receiveHead() catch return;
            if (kept and s.hangsUp()) {
                if (s.options.hang_up == .at_once) return;
                var nowhere: Io.Writer.Discarding = .init(&write_buffer);
                server.out = &nowhere.writer;
                return s.answer(&request);
            }
            s.answering(.one_more);
            defer s.answering(.one_fewer);
            try s.answer(&request);
            if (!s.options.keep_alive) return;
        }
    }

    /// What git's HTTP backend does for upload-pack, with `program` as the
    /// upload-pack: the advertisement for `info/refs`, behind the service
    /// line in v0; one stateless request for a `POST`, inflated first when
    /// it came gzipped.
    fn serveUploadPack(
        s: *HttpServer,
        arena: Allocator,
        request: *std.http.Server.Request,
        program_path: []const u8,
        path: []const u8,
        body: []const u8,
        git_protocol: ?[]const u8,
        content_encoding: ?[]const u8,
    ) !void {
        const io = s.io;
        const info_refs = std.mem.endsWith(u8, path, "/info/refs");
        const repo_path = path[0 .. path.len - (if (info_refs) "/info/refs".len else "/git-upload-pack".len)];
        const full = try arena.print("{s}{s}", .{ s.root, repo_path });
        var env = try s.env.clone(arena);
        const v2 = s.options.protocol_v2 and git_protocol != null and std.mem.find(u8, git_protocol.?, "version=2") != null;
        if (v2) try env.put("GIT_PROTOCOL", "version=2");
        var input = body;
        if (content_encoding) |ce| if (std.ascii.eqlIgnoreCase(ce, "gzip")) {
            var in: Io.Reader = .fixed(body);
            var window: [(1 << 15) + 4096]u8 = undefined;
            var inflate = try warp.Inflate.Reader.init(&in, &window, .{ .accept = .gzip });
            input = try inflate.interface.allocRemaining(arena, .limited(1 << 30));
        };
        var outcome = try program.run(s.gpa, io, .{ .environ = &env }, .{
            .argv = &.{ program_path, if (info_refs) "--advertise-refs" else "--stateless-rpc", full },
            .stderr = .capture,
        }, .{
            .input = input,
        });
        defer outcome.deinit(s.gpa);
        var answer_bytes: std.ArrayList(u8) = .empty;
        if (info_refs and !v2) try answer_bytes.appendSlice(arena, "001e# service=git-upload-pack\n0000");
        try answer_bytes.appendSlice(arena, outcome.stdout);
        const content_type = if (info_refs) "application/x-git-upload-pack-advertisement" else "application/x-git-upload-pack-result";
        try request.respond(answer_bytes.items, .{
            .keep_alive = s.options.keep_alive,
            .extra_headers = &.{.{ .name = "Content-Type", .value = content_type }},
        });
    }

    /// The file `sub_path` under the root, or 404.
    /// Whether a static host serves `path` as the file it names, as git's
    /// backend does for a dumb client (its `send_local_file`): `HEAD`, a
    /// loose object, a pack or its index, and the alternates files. git's
    /// backend makes `info/refs` and `objects/info/packs` up, and answers
    /// them still.
    fn hostedAsIs(path: []const u8) bool {
        if (std.mem.endsWith(u8, path, "/HEAD")) return true;
        if (std.mem.endsWith(u8, path, "/objects/info/alternates") or std.mem.endsWith(u8, path, "/objects/info/http-alternates")) return true;
        const objects = std.mem.find(u8, path, "/objects/") orelse return false;
        const rest = path[objects + "/objects/".len ..];
        if (std.mem.startsWith(u8, rest, "pack/pack-")) return std.mem.endsWith(u8, rest, ".pack") or std.mem.endsWith(u8, rest, ".idx");
        if (rest.len != 2 + 1 + 38 or rest[2] != '/') return false;
        for (rest[0..2]) |c| if (!std.ascii.isHex(c)) return false;
        for (rest[3..]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    fn serveFile(s: *HttpServer, arena: Allocator, request: *std.http.Server.Request, sub_path: []const u8) !void {
        const full = try std.Io.Dir.path.join(arena, &.{ s.root, sub_path });
        const kept_back = s.options.absent != null and std.mem.endsWith(u8, sub_path, "/HEAD");
        const read: ?[]u8 = if (kept_back) null else Io.Dir.cwd().readFileAlloc(s.io, full, arena, .limited(1 << 30)) catch null;
        const data = read orelse
            return request.respond("", .{ .status = s.options.absent orelse .not_found, .keep_alive = s.options.keep_alive });
        return request.respond(data, .{ .keep_alive = s.options.keep_alive });
    }

    fn logCookie(s: *HttpServer, value: []const u8) !void {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        try s.cookies.print(s.gpa, "{s}\n", .{value});
    }

    /// Answer the next `times` requests for `/<repository>/info/refs` with
    /// 500, whoever makes them.
    pub fn failFirst(s: *HttpServer, repository: []const u8, times: u32) void {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        s.failing = .{ .repository = repository, .times = times };
    }

    /// How a request is answered before anything looks at it.
    const Refused = enum { no, rate_limited, failed };

    /// Log a request, and say whether it is answered 429 or 500.
    fn logRequest(s: *HttpServer, method: std.http.Method, target: []const u8, auth: bool, gzip: bool) !Refused {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        try s.log.print(s.gpa, "{s} {s} {s}{s}\n", .{ @tagName(method), target, if (auth) "auth" else "-", if (gzip) " gzip" else "" });
        const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
        if (!std.mem.endsWith(u8, path, "/info/refs")) return .no;
        const repository = path[1 .. path.len - "/info/refs".len];
        if (s.failing.times != 0 and std.mem.eql(u8, repository, s.failing.repository)) {
            s.failing.times -= 1;
            return .failed;
        }
        const limit = s.options.rate_limit orelse return .no;
        if (s.rate_limited >= limit.times) return .no;
        s.rate_limited += 1;
        return .rate_limited;
    }

    /// A 429, with the `Retry-After` the options give, or a 500.
    fn respondRefused(s: *HttpServer, request: *std.http.Server.Request, refused: Refused) !void {
        if (refused == .failed) return request.respond("", .{ .status = .internal_server_error, .keep_alive = s.options.keep_alive });
        const after: []const std.http.Header = if (s.options.rate_limit.?.retry_after) |v| &.{.{ .name = "Retry-After", .value = v }} else &.{};
        return request.respond("", .{ .status = .too_many_requests, .keep_alive = s.options.keep_alive, .extra_headers = after });
    }

    /// Where a `GET` of `path` is redirected, or `null`: `/moved/<rest>`
    /// to `/<rest>`, and under `redirect_objects` a repository's objects
    /// to `/files/`.
    fn redirectFor(s: *HttpServer, arena: Allocator, path: []const u8, query: []const u8) !?[]const u8 {
        if (s.options.redirect and std.mem.startsWith(u8, path, "/moved/")) {
            return try arena.print("{s}{s}{s}{s}", .{ s.options.redirect_to orelse "", path["/moved".len..], if (query.len != 0) "?" else "", query });
        }
        if (s.options.redirect_objects and !std.mem.startsWith(u8, path, "/files/") and std.mem.find(u8, path, "/objects/") != null) {
            return try arena.print("{s}/files{s}", .{ s.options.redirect_to orelse "", path });
        }
        return null;
    }

    fn answer(s: *HttpServer, request: *std.http.Server.Request) !void {
        const io = s.io;
        const gpa = s.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const method = request.head.method;
        const target = try arena.dupe(u8, request.head.target);
        var git_protocol: ?[]const u8 = null;
        var authorization: ?[]const u8 = null;
        var content_type: ?[]const u8 = null;
        var content_encoding: ?[]const u8 = null;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "git-protocol")) git_protocol = try arena.dupe(u8, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorization = try arena.dupe(u8, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "content-type")) content_type = try arena.dupe(u8, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "content-encoding")) content_encoding = try arena.dupe(u8, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "cookie")) try s.logCookie(header.value);
        }
        const refused = try s.logRequest(method, target, authorization != null, content_encoding != null);
        if (refused != .no) return s.respondRefused(request, refused);

        const question = std.mem.findScalar(u8, target, '?');
        const path = target[0 .. question orelse target.len];
        const query = if (question) |q| target[q + 1 ..] else "";

        if (method == .GET) if (try s.redirectFor(arena, path, query)) |location| {
            return request.respond("", .{ .status = .found, .keep_alive = s.options.keep_alive, .extra_headers = &.{.{ .name = "Location", .value = location }} });
        };
        if (s.options.files and method == .GET and std.mem.startsWith(u8, path, "/files/")) return s.serveFile(arena, request, path["/files/".len..]);
        const stored = hostedAsIs(path) or (s.options.stored_packs and std.mem.endsWith(u8, path, "/objects/info/packs"));
        if (s.options.static and !s.options.static_backend and method == .GET and stored) return s.serveFile(arena, request, path[1..]);

        var remote_user: ?[]const u8 = null;
        if (s.options.basic_auth) |auth| if (method == .POST or !s.options.post_auth_only) {
            const expected_plain = try arena.print("{s}:{s}", .{ auth.user, auth.password });
            const encoder = std.base64.standard.Encoder;
            const expected = try arena.alloc(u8, "Basic ".len + encoder.calcSize(expected_plain.len));
            @memcpy(expected[0.."Basic ".len], "Basic ");
            _ = encoder.encode(expected["Basic ".len..], expected_plain);
            const bearer_ok = if (s.options.bearer) |token| blk: {
                const want = try arena.print("Bearer {s}", .{token});
                break :blk authorization != null and std.mem.eql(u8, authorization.?, want);
            } else false;
            if (!bearer_ok and (authorization == null or !std.mem.eql(u8, authorization.?, expected))) {
                const basic: std.http.Header = .{ .name = "WWW-Authenticate", .value = "Basic realm=\"relic\"" };
                const bearer: std.http.Header = .{ .name = "WWW-Authenticate", .value = "Bearer realm=\"relic\"" };
                const plain: std.http.Header = .{ .name = "Content-Type", .value = "text/plain" };
                var challenge: std.ArrayList(std.http.Header) = .empty;
                try challenge.append(arena, basic);
                if (s.options.bearer != null) try challenge.append(arena, bearer);
                if (s.options.refusal_text != null) try challenge.append(arena, plain);
                return request.respond(s.options.refusal_text orelse "", .{ .status = .unauthorized, .keep_alive = s.options.keep_alive, .extra_headers = challenge.items });
            }
            remote_user = auth.user;
        };

        var body: []const u8 = "";
        if (method == .POST) {
            var body_buffer: [8192]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&body_buffer);
            body = try body_reader.allocRemaining(arena, .limited(1 << 30));
        }

        if (s.options.upload_pack) |program_path| {
            if ((std.mem.endsWith(u8, path, "/info/refs") and std.mem.eql(u8, query, "service=git-upload-pack")) or
                std.mem.endsWith(u8, path, "/git-upload-pack"))
            {
                return s.serveUploadPack(arena, request, program_path, path, body, git_protocol, content_encoding);
            }
        }

        var cgi_env = try s.env.clone(arena);
        try cgi_env.put("GIT_PROJECT_ROOT", s.root);
        try cgi_env.put("GIT_HTTP_EXPORT_ALL", "1");
        try cgi_env.put("PATH_INFO", path);
        try cgi_env.put("REQUEST_METHOD", @tagName(method));
        try cgi_env.put("QUERY_STRING", if (s.options.static) "" else query);
        try cgi_env.put("REMOTE_ADDR", "127.0.0.1");
        if (content_type) |ct| try cgi_env.put("CONTENT_TYPE", ct);
        if (content_encoding) |ce| try cgi_env.put("HTTP_CONTENT_ENCODING", ce);
        if (method == .POST) try cgi_env.put("CONTENT_LENGTH", try arena.print("{d}", .{body.len}));
        if (s.options.protocol_v2) {
            if (git_protocol) |value| try cgi_env.put("GIT_PROTOCOL", value);
        }
        if (remote_user) |user| try cgi_env.put("REMOTE_USER", user);

        var outcome = try program.run(gpa, io, .{ .environ = &cgi_env }, .{
            .argv = &.{ "git", "http-backend" },
            .stderr = .capture,
        }, .{
            .input = body,
        });
        defer outcome.deinit(gpa);
        const output = outcome.stdout;
        const split = std.mem.find(u8, output, "\r\n\r\n") orelse {
            std.debug.print("git http-backend answered nothing ({any}):\n{s}\n", .{ outcome.term, outcome.stderr });
            return error.MalformedCgiResponse;
        };
        var status: u16 = 200;
        var response_headers: std.ArrayList(std.http.Header) = .empty;
        var lines = std.mem.splitSequence(u8, output[0..split], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "status")) {
                status = std.fmt.parseInt(u16, value[0..3], 10) catch 500;
            } else if (s.options.loose_content_type and std.ascii.eqlIgnoreCase(name, "content-type")) {
                const capitals = try std.ascii.allocUpperString(arena, value);
                try response_headers.append(arena, .{ .name = name, .value = try arena.print("{s} ; charset=utf-8", .{capitals}) });
            } else try response_headers.append(arena, .{ .name = name, .value = value });
        }
        if (s.options.set_cookie) |cookie| try response_headers.append(arena, .{ .name = "Set-Cookie", .value = cookie });
        if (method == .POST) if (s.options.stall) |wait| try io.sleep(wait, .awake);
        try request.respond(output[split + 4 ..], .{
            .status = @fromBackingInt(@intCast(status)),
            .keep_alive = s.options.keep_alive,
            .extra_headers = response_headers.items,
        });
    }
};

/// git's own daemon on 127.0.0.1: every connection the test accepts is
/// handed to `git daemon --inetd --verbose --base-path=<root>`, which serves
/// it on its standard input and output, relayed here. So no port is raced
/// for, and the client's side is a real TCP connection. What the daemon
/// logged is kept: the virtual host and the protocol a request named, the
/// path it asked for, and why it was refused.
pub const DaemonServer = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    /// `--base-path`: the directory a request's path is taken under.
    root: []u8,
    env: Environ.Map,
    options: DaemonOptions,
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    /// What the daemon wrote on its standard error, every connection's.
    log: std.ArrayList(u8) = .empty,
    log_mutex: Io.Mutex = .init,
    /// Connections accepted and not yet over, their logs still to come.
    active: u32 = 0,

    /// What the daemon serves.
    pub const DaemonOptions = struct {
        /// `--export-all`: every repository, where off only one holding
        /// `git-daemon-export-ok` is served.
        export_all: bool = true,
        /// `--enable=receive-pack`: pushes are taken.
        receive_pack: bool = false,
    };

    /// Listen on an ephemeral port and serve the repositories under `root`.
    pub fn start(gpa: Allocator, io: Io, root: Io.Dir, options: DaemonOptions) !*DaemonServer {
        try testgit.requireGit(gpa, io);
        const s = try gpa.create(DaemonServer);
        errdefer gpa.destroy(s);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        var env = try environ(gpa);
        errdefer env.deinit();
        const root_path = try absolutePath(gpa, io, root);
        errdefer gpa.free(root_path);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .root = root_path,
            .env = env,
            .options = options,
        };
        s.task = io.concurrent(serve, .{s}) catch return error.SkipZigTest;
        return s;
    }

    /// Stop serving and release everything.
    pub fn stop(s: *DaemonServer) void {
        const io = s.io;
        s.stopping.store(true, .release);
        s.task.cancel(io);
        s.listener.deinit(io);
        s.handlers.cancel(io);
        s.env.deinit();
        s.gpa.free(s.root);
        s.log.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    /// `git://127.0.0.1:<port>/<path>`. The result is the caller's.
    pub fn url(s: *const DaemonServer, gpa: Allocator, path: []const u8) ![]u8 {
        return gpa.print("git://127.0.0.1:{d}/{s}", .{ s.port, path });
    }

    /// What the daemon logged, once every connection accepted is over.
    /// A client that has its answer has been accepted, so its log is in.
    /// The result is the caller's.
    pub fn logged(s: *DaemonServer, gpa: Allocator) ![]u8 {
        while (true) {
            {
                s.log_mutex.lockUncancelable(s.io);
                defer s.log_mutex.unlock(s.io);
                if (s.active == 0) return gpa.dupe(u8, s.log.items);
            }
            try s.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    fn serve(s: *DaemonServer) void {
        while (!s.stopping.load(.acquire)) {
            const stream = testing_io.accept(&s.listener, s.io) orelse return;
            if (s.stopping.load(.acquire)) return stream.close(s.io);
            s.count(.one_more);
            s.handlers.concurrent(s.io, serveConnection, .{ s, stream }) catch {
                s.count(.one_fewer);
                stream.close(s.io);
            };
        }
    }

    fn count(s: *DaemonServer, by: enum { one_more, one_fewer }) void {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        switch (by) {
            .one_more => s.active += 1,
            .one_fewer => s.active -= 1,
        }
    }

    fn serveConnection(s: *DaemonServer, stream: Io.net.Stream) void {
        defer s.count(.one_fewer);
        defer stream.close(s.io);
        s.relay(stream) catch {};
    }

    /// One connection through one `git daemon --inetd`: what the client
    /// sends goes to its standard input, ended when the client's ends, and
    /// what it writes goes back, until it exits.
    fn relay(s: *DaemonServer, stream: Io.net.Stream) !void {
        const io = s.io;
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        // Under --inetd the daemon logs to syslog unless told otherwise.
        try argv.appendSlice(arena, &.{ "git", "daemon", "--inetd", "--verbose", "--log-destination=stderr", try arena.print("--base-path={s}", .{s.root}) });
        if (s.options.export_all) try argv.append(arena, "--export-all");
        if (s.options.receive_pack) try argv.append(arena, "--enable=receive-pack");
        var running = try program.start(s.gpa, io, .{ .environ = &s.env }, .{ .argv = argv.items, .stderr = .capture });
        defer running.deinit(io);
        // The feed owns the daemon's standard input from here, and closes it.
        var owned_stdin = running.child.takeStdin().?;
        var stdin: Io.File = undefined;
        owned_stdin.take(&stdin);
        var client_read: [16 * 1024]u8 = undefined;
        var client_write: [16 * 1024]u8 = undefined;
        var daemon_read: [16 * 1024]u8 = undefined;
        var from_client = stream.reader(io, &client_read);
        var to_client = stream.writer(io, &client_write);
        var from_daemon = running.child.stdoutFile().?.readerStreaming(io, &daemon_read);
        var upward = io.concurrent(feed, .{ io, &from_client.interface, stdin }) catch {
            stdin.close(io);
            return error.SkipZigTest;
        };
        copy(&from_daemon.interface, &to_client.interface);
        upward.cancel(io);
        _ = try running.wait(io);
        var stderr = running.child.takeStderr() orelse return;
        defer stderr.deinit(io);
        var log_read: [4096]u8 = undefined;
        var from_log = stderr.borrow().readerStreaming(io, &log_read);
        const said = try from_log.interface.allocRemaining(arena, .unlimited);
        s.log_mutex.lockUncancelable(io);
        defer s.log_mutex.unlock(io);
        try s.log.appendSlice(s.gpa, said);
    }

    /// The client's bytes to the daemon's standard input, which is closed
    /// when the client's stream ends or the relay stops.
    fn feed(io: Io, from: *Io.Reader, stdin: Io.File) void {
        defer stdin.close(io);
        var buffer: [16 * 1024]u8 = undefined;
        var to = stdin.writerStreaming(io, &buffer);
        copy(from, &to.interface);
    }
};

/// TLS on 127.0.0.1 in front of answers a test writes beforehand:
/// `openssl s_server -HTTP` answers each `GET /<target>` with the file
/// `<target>` under its directory, which holds a whole HTTP response, and
/// then closes the connection. A test of what a client trusts and presents
/// needs a server git's own TLS library talks to as well; OpenSSL's answers
/// only `GET`, so what goes through it asks nothing more:
/// a fetch whose objects are already here, an object's download. One
/// connection at a time. `error.SkipZigTest` without `openssl`.
pub const TlsFront = struct {
    gpa: Allocator,
    running: program.Running,
    env: Environ.Map,
    dir: std.testing.TmpDir,
    /// The directory the answers are read from.
    www: Io.Dir,
    /// The port TLS is served on.
    port: u16,
    /// The certificate, which is its own authority: a PEM file.
    cert_path: []u8,
    /// A directory holding the certificate under its OpenSSL hash name,
    /// as `http.sslCAPath` wants one.
    ca_dir: []u8,

    /// How the front is set up besides its certificate.
    pub const Options = struct {
        /// Require a client certificate signed by the authority in this
        /// PEM file.
        client_ca: ?[]const u8 = null,
        /// An RSA key for the front's own certificate, in place of an EC one.
        rsa: bool = false,
        /// The one TLS version spoken, as `s_server` takes it (`-tls1_2`).
        version: ?[]const u8 = null,
        /// Write the certificate's public key beside it, as `pub.pem` and
        /// `pub.der`, for a client to pin.
        public_key: bool = false,
    };

    /// Make a certificate and start serving TLS.
    pub fn start(gpa: Allocator, io: Io, options: Options) !*TlsFront {
        const f = try gpa.create(TlsFront);
        errdefer gpa.destroy(f);
        var env = try opensslEnviron(gpa);
        errdefer env.deinit();
        var dir = std.testing.tmpDir(.{ .iterate = true });
        errdefer dir.cleanup();
        const base = try absolutePath(gpa, io, dir.dir);
        defer gpa.free(base);
        const cert_path = try std.Io.Dir.path.join(gpa, &.{ base, "cert.pem" });
        errdefer gpa.free(cert_path);
        const key_path = try std.Io.Dir.path.join(gpa, &.{ base, "key.pem" });
        defer gpa.free(key_path);
        const ca_dir = try std.Io.Dir.path.join(gpa, &.{ base, "ca" });
        errdefer gpa.free(ca_dir);

        // An EC key unless asked for RSA, and the address as both an IP and
        // a DNS name, so a client matching either finds it.
        // `lfs.example.invalid` is the name a test reaches it by through a
        // proxy.
        var made = program.run(gpa, io, .{ .environ = &env }, .{ .argv = &.{
            "openssl",                             "req",                                                               "-x509",                                                                     "-newkey",
            if (options.rsa) "rsa:2048" else "ec", "-pkeyopt",                                                          if (options.rsa) "rsa_keygen_bits:2048" else "ec_paramgen_curve:prime256v1", "-nodes",
            "-keyout",                             key_path,                                                            "-out",                                                                      cert_path,
            "-days",                               "2",                                                                 "-subj",                                                                     "/CN=127.0.0.1",
            "-addext",                             "subjectAltName=IP:127.0.0.1,DNS:127.0.0.1,DNS:lfs.example.invalid",
        } }, .{}) catch return error.SkipZigTest;
        defer made.deinit(gpa);
        if (!made.succeeded()) return error.SkipZigTest;
        try dir.dir.createDirPath(io, "ca");
        try dir.dir.copyFile("cert.pem", dir.dir, "ca/cert.pem", io, .{});
        // OpenSSL looks up CApath certificates by their subject hash. A
        // copied file works on Windows too, where rehash's symlink may not.
        var hashed = try program.run(gpa, io, .{ .environ = &env }, .{
            .argv = &.{ "openssl", "x509", "-hash", "-noout", "-in", cert_path },
        }, .{});
        defer hashed.deinit(gpa);
        if (!hashed.succeeded()) return error.SkipZigTest;
        const ca_name = try gpa.print("ca/{s}.0", .{std.mem.trim(u8, hashed.stdout, "\r\n")});
        defer gpa.free(ca_name);
        try dir.dir.copyFile("cert.pem", dir.dir, ca_name, io, .{});
        if (options.public_key) for ([_][]const u8{ "PEM", "DER" }, [_][]const u8{ "pub.pem", "pub.der" }) |form, name| {
            var written = try program.run(gpa, io, .{ .environ = &env }, .{
                .argv = &.{ "openssl", "pkey", "-in", key_path, "-pubout", "-outform", form, "-out", name },
                .cwd = .{ .dir = .of(dir.dir) },
            }, .{});
            defer written.deinit(gpa);
            if (!written.succeeded()) return error.SkipZigTest;
        };

        try dir.dir.createDirPath(io, "www");
        var www = try dir.dir.openDir(io, "www", .{});
        errdefer www.close(io);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        // The answers are read as bytes, which Windows would read as text.
        try argv.appendSlice(gpa, &.{ "openssl", "s_server", "-accept", "127.0.0.1:0", "-cert", cert_path, "-key", key_path, "-HTTP", "-http_server_binmode" });
        if (options.client_ca) |ca| try argv.appendSlice(gpa, &.{ "-Verify", "1", "-verify_return_error", "-CAfile", ca });
        if (options.version) |flag| try argv.append(gpa, flag);
        var running = program.start(gpa, io, .{ .environ = &env }, .{
            .argv = argv.items,
            .cwd = .{ .dir = .of(www) },
            .stderr = .ignore,
        }) catch return error.SkipZigTest;
        errdefer running.deinit(io);
        var line_buf: [256]u8 = undefined;
        var reader = running.child.stdoutFile().?.readerStreaming(io, &line_buf);
        const port = while (true) {
            const line = reader.interface.takeDelimiterExclusive('\n') catch return error.SkipZigTest;
            reader.interface.toss(1);
            const prefix = "ACCEPT 127.0.0.1:";
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            break std.fmt.parseUnsigned(u16, std.mem.trim(u8, line[prefix.len..], " \r"), 10) catch return error.SkipZigTest;
        };
        f.* = .{ .gpa = gpa, .running = running, .env = env, .dir = dir, .www = www, .port = port, .cert_path = cert_path, .ca_dir = ca_dir };
        return f;
    }

    /// Answer `GET /<target>` with `response`, a whole HTTP response.
    pub fn answer(f: *TlsFront, io: Io, target: []const u8, response: []const u8) !void {
        var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const name = if (builtin.target.os.tag == .windows) try msysName(&name_buffer, target) else target;
        if (std.Io.Dir.path.dirname(name)) |parent| try f.www.createDirPath(io, parent);
        try f.www.writeFile(io, .{ .sub_path = name, .data = response });
    }

    /// Answer git's request for the refs of `repo`, a path under `server`,
    /// as `server` answers it in protocol v0: the only request a fetch
    /// makes whose objects are already here.
    pub fn mirrorRefs(f: *TlsFront, io: Io, server: *HttpServer, repo: []const u8) !void {
        const gpa = f.gpa;
        const target = try gpa.print("{s}/info/refs?service=git-upload-pack", .{repo});
        defer gpa.free(target);
        const url = try server.url(gpa, target);
        defer gpa.free(url);
        var client: uplink.Client = .init(gpa, .{ .decompress = false });
        defer client.deinit(io);
        var response = try client.send(io, .{ .url = url });
        defer response.deinit(io);
        if (response.status != .ok) return error.TestUnexpectedResult;
        const body = try response.collect(gpa, io, .limited(1 << 20));
        defer gpa.free(body);
        const whole = try gpa.print("HTTP/1.0 200 OK\r\nContent-Type: {s}\r\nCache-Control: no-cache\r\n\r\n{s}", .{ response.headers.get("content-type") orelse "", body });
        defer gpa.free(whole);
        try f.answer(io, target, whole);
    }

    /// Stop serving and release everything.
    pub fn stop(f: *TlsFront, io: Io) void {
        f.running.deinit(io);
        f.www.close(io);
        f.env.deinit();
        f.gpa.free(f.cert_path);
        f.gpa.free(f.ca_dir);
        f.dir.cleanup();
        f.gpa.destroy(f);
    }
};

/// Give `r` every object of `repo.git` under `root`, the directory a test
/// server serves, through its alternates, and have it speak protocol v0: a
/// fetch over `TlsFront` then makes the one request the front answers, a
/// `GET` of the refs.
pub fn alreadyHas(gpa: Allocator, io: Io, root: Io.Dir, r: *testgit.Repo) !void {
    const root_path = try absolutePath(gpa, io, root);
    defer gpa.free(root_path);
    const objects = try gpa.print("{s}/repo.git/objects\n", .{root_path});
    defer gpa.free(objects);
    try r.writeFile(io, ".git/objects/info/alternates", objects);
    try r.setConfig(io, "protocol.version", "0");
}

/// `environ`, with OpenSSL 3's own directory first on `PATH` where a
/// package manager keeps it apart from the system's LibreSSL (macOS), and
/// on Windows where Git for Windows keeps its `openssl.exe`.
/// `name` as git for Windows' `openssl`, an MSYS program, finds it on disk:
/// a character Windows refuses in a file name, such as a query's `?`, is
/// kept at U+F000 plus its code, which in UTF-8 is EF 80 and 80 plus it.
fn msysName(buffer: []u8, name: []const u8) error{NameTooLong}![]const u8 {
    var w: Io.Writer = .fixed(buffer);
    for (name) |c| switch (c) {
        '?', '*', ':', '<', '>', '|', '"' => w.writeAll(&.{ 0xEF, 0x80, 0x80 | c }) catch return error.NameTooLong,
        else => w.writeByte(c) catch return error.NameTooLong,
    };
    return w.buffered();
}

fn opensslEnviron(gpa: Allocator) !Environ.Map {
    var env = try environ(gpa);
    errdefer env.deinit();
    const before: []const u8 = switch (builtin.target.os.tag) {
        .macos => "/opt/homebrew/opt/openssl@3/bin:/usr/local/opt/openssl@3/bin:",
        .windows => "C:\\Program Files\\Git\\usr\\bin;",
        else => return env,
    };
    const path = try std.mem.concat(gpa, u8, &.{ before, env.get("PATH") orelse "" });
    defer gpa.free(path);
    try env.put("PATH", path);
    // The MSYS runtime would take an argument such as `-subj /CN=127.0.0.1`
    // for a path and rewrite it.
    if (builtin.target.os.tag == .windows) try env.put("MSYS2_ARG_CONV_EXCL", "*");
    return env;
}

/// Certificates made for one test by `openssl`: an authority for clients,
/// a stranger no server trusts, a server certificate for 127.0.0.1, and
/// for each kind of key a client certificate the authority signed, the key
/// plain and encrypted, and one the stranger signed.
pub const Pki = struct {
    gpa: Allocator,
    dir: std.testing.TmpDir,
    base: []u8,
    env: Environ.Map,

    /// The kinds of key: RSA, ECDSA on P-256 and P-384, Ed25519.
    pub const kinds = [_][]const u8{ "rsa", "p256", "p384", "ed25519" };
    /// What every encrypted key opens with.
    pub const passphrase = "correct-horse";

    /// Make them all in a new temporary directory. `error.SkipZigTest`
    /// without `openssl`.
    pub fn make(gpa: Allocator, io: Io) !*Pki {
        const p = try gpa.create(Pki);
        errdefer gpa.destroy(p);
        var env = try opensslEnviron(gpa);
        errdefer env.deinit();
        var dir = std.testing.tmpDir(.{ .iterate = true });
        errdefer dir.cleanup();
        const base = try absolutePath(gpa, io, dir.dir);
        p.* = .{ .gpa = gpa, .dir = dir, .base = base, .env = env };
        errdefer gpa.free(base);
        try p.openssl(io, &.{ "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "ca.key", "-out", "ca.pem", "-days", "2", "-subj", "/CN=relic-test-ca" });
        try p.openssl(io, &.{ "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "stranger.key", "-out", "stranger.pem", "-days", "2", "-subj", "/CN=relic-test-stranger" });
        try p.openssl(io, &.{ "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "server.key", "-out", "server.pem", "-days", "2", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1,DNS:127.0.0.1" });
        for (kinds) |kind| {
            const key = try gpa.print("{s}.key", .{kind});
            defer gpa.free(key);
            const csr = try gpa.print("{s}.csr", .{kind});
            defer gpa.free(csr);
            const cert = try gpa.print("{s}.pem", .{kind});
            defer gpa.free(cert);
            const strange = try gpa.print("{s}.stranger.pem", .{kind});
            defer gpa.free(strange);
            const enc = try gpa.print("{s}.enc.key", .{kind});
            defer gpa.free(enc);
            const subject = try gpa.print("/CN=client-{s}", .{kind});
            defer gpa.free(subject);
            const algorithm: []const []const u8 = if (std.mem.eql(u8, kind, "rsa"))
                &.{ "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048" }
            else if (std.mem.eql(u8, kind, "p256"))
                &.{ "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256" }
            else if (std.mem.eql(u8, kind, "p384"))
                &.{ "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-384" }
            else
                &.{ "-algorithm", "ED25519" };
            var genpkey: std.ArrayList([]const u8) = .empty;
            defer genpkey.deinit(gpa);
            try genpkey.append(gpa, "genpkey");
            try genpkey.appendSlice(gpa, algorithm);
            try genpkey.appendSlice(gpa, &.{ "-out", key });
            try p.openssl(io, genpkey.items);
            try p.openssl(io, &.{ "req", "-new", "-key", key, "-subj", subject, "-out", csr });
            try p.openssl(io, &.{ "x509", "-req", "-in", csr, "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "7", "-days", "2", "-out", cert });
            try p.openssl(io, &.{ "x509", "-req", "-in", csr, "-CA", "stranger.pem", "-CAkey", "stranger.key", "-set_serial", "8", "-days", "2", "-out", strange });
            try p.openssl(io, &.{ "pkcs8", "-topk8", "-in", key, "-v2", "aes-256-cbc", "-passout", "pass:" ++ passphrase, "-out", enc });
        }
        // OpenSSL's older encrypted PEM, the only encrypted key git-lfs reads.
        try p.openssl(io, &.{ "rsa", "-in", "rsa.key", "-traditional", "-aes256", "-passout", "pass:" ++ passphrase, "-out", "rsa.legacy.key" });
        try p.openssl(io, &.{ "ec", "-in", "p256.key", "-aes128", "-passout", "pass:" ++ passphrase, "-out", "p256.legacy.key" });
        return p;
    }

    fn openssl(p: *Pki, io: Io, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(p.gpa);
        try argv.append(p.gpa, "openssl");
        try argv.appendSlice(p.gpa, args);
        var made = program.run(p.gpa, io, .{ .environ = &p.env }, .{
            .argv = argv.items,
            .cwd = .{ .dir = .of(p.dir.dir) },
        }, .{}) catch return error.SkipZigTest;
        defer made.deinit(p.gpa);
        if (!made.succeeded()) return error.SkipZigTest;
    }

    /// The absolute path of `name`, in `gpa`.
    pub fn path(p: *const Pki, name: []const u8) ![]u8 {
        return std.Io.Dir.path.join(p.gpa, &.{ p.base, name });
    }

    /// Remove them all.
    pub fn destroy(p: *Pki) void {
        p.env.deinit();
        p.dir.cleanup();
        p.gpa.free(p.base);
        p.gpa.destroy(p);
    }
};

/// A proxy on 127.0.0.1, as a company runs one: `CONNECT host:port` opens a
/// tunnel, and a request with an absolute URL is passed on to its host. It
/// notes each request's first line, so a test can say what went through it.
/// Each connection is served on its own, and a tunnel carries either side's
/// end to the other (`carry`).
pub const Proxy = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    log: std.ArrayList(u8) = .empty,
    log_mutex: Io.Mutex = .init,
    /// Every `CONNECT`'s whole head, its user agent's version left out.
    connects: std.ArrayList(u8) = .empty,
    /// The first bytes the client sent inside each tunnel, up to 512.
    tunnel_starts: std.ArrayList([]u8) = .empty,
    /// `user:password` the proxy requires with `Proxy-Authorization: Basic`,
    /// answering 407 without it.
    basic: ?[]const u8 = null,
    /// How the proxy asks for `basic`'s credentials: Basic, or Digest with
    /// `qop=auth` and the algorithm named.
    scheme: enum { basic, digest_md5, digest_sha256 } = .basic,
    /// Every request's method and how it was answered for — `none`,
    /// `basic`, `digest` — and whether that was taken, one to a line.
    auth_log: std.ArrayList(u8) = .empty,

    /// Listen on an ephemeral port. With `basic`, a request without those
    /// credentials is answered 407.
    pub fn start(gpa: Allocator, io: Io, basic: ?[]const u8) !*Proxy {
        return startAsking(gpa, io, basic, .basic);
    }

    /// `start`, asking for `basic`'s credentials in `scheme`.
    pub fn startAsking(gpa: Allocator, io: Io, basic: ?[]const u8, scheme: @FieldType(Proxy, "scheme")) !*Proxy {
        const p = try gpa.create(Proxy);
        errdefer gpa.destroy(p);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        p.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.socket.address.getPort(), .basic = basic, .scheme = scheme };
        p.task = io.concurrent(serve, .{p}) catch return error.SkipZigTest;
        return p;
    }

    /// Stop and release everything.
    pub fn stop(p: *Proxy) void {
        const io = p.io;
        p.stopping.store(true, .release);
        p.task.cancel(io);
        p.listener.deinit(io);
        p.handlers.cancel(io);
        p.log.deinit(p.gpa);
        p.auth_log.deinit(p.gpa);
        p.connects.deinit(p.gpa);
        for (p.tunnel_starts.items) |b| p.gpa.free(b);
        p.tunnel_starts.deinit(p.gpa);
        p.gpa.destroy(p);
    }

    /// `http://127.0.0.1:<port>`. The result is the caller's.
    pub fn url(p: *const Proxy, gpa: Allocator) ![]u8 {
        return gpa.print("http://127.0.0.1:{d}", .{p.port});
    }

    /// The first line of every request so far, one per line, and forget
    /// them. The result is the caller's.
    pub fn take(p: *Proxy, gpa: Allocator) ![]u8 {
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        defer p.log.clearRetainingCapacity();
        return gpa.dupe(u8, p.log.items);
    }

    /// Every `CONNECT` head so far, with a `User-Agent: git/` line's value
    /// cut after `git/`, and forget them. The result is the caller's.
    pub fn takeConnects(p: *Proxy, gpa: Allocator) ![]u8 {
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        defer p.connects.clearRetainingCapacity();
        return gpa.dupe(u8, p.connects.items);
    }

    /// Check that every tunnel so far carried TLS from its first byte — a
    /// handshake record, `0x16 0x03` — and no request line in the clear,
    /// and forget them. Returns how many there were.
    pub fn expectTlsInTunnels(p: *Proxy) !usize {
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        defer {
            for (p.tunnel_starts.items) |b| p.gpa.free(b);
            p.tunnel_starts.clearRetainingCapacity();
        }
        for (p.tunnel_starts.items) |bytes| {
            try std.testing.expect(bytes.len >= 2);
            try expect.equal(@as(u8, 0x16), bytes[0]);
            try expect.equal(@as(u8, 0x03), bytes[1]);
            try std.testing.expect(std.mem.find(u8, bytes, " HTTP/1.") == null);
        }
        return p.tunnel_starts.items.len;
    }

    /// The auth log so far, and forget it. The result is the caller's.
    pub fn takeAuth(p: *Proxy, gpa: Allocator) ![]u8 {
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        defer p.auth_log.clearRetainingCapacity();
        return gpa.dupe(u8, p.auth_log.items);
    }

    const digest_nonce = "dcd98b7102dd2f0e8b11d0f600bfb0c093";

    /// Whether `value` is a Digest answer to this proxy's challenge for
    /// `method` to `target`, worked out here from RFC 7616 alone.
    fn digestTaken(p: *Proxy, value: []const u8, method: []const u8, target: []const u8, credentials: []const u8) bool {
        var params: [16][2][]const u8 = undefined;
        var n: usize = 0;
        var rest = value["Digest ".len..];
        while (rest.len != 0 and n < params.len) {
            rest = std.mem.trimStart(u8, rest, " ,");
            const eq = std.mem.findScalar(u8, rest, '=') orelse break;
            const key = rest[0..eq];
            rest = rest[eq + 1 ..];
            var v: []const u8 = undefined;
            if (rest.len != 0 and rest[0] == '"') {
                const end = std.mem.findScalarPos(u8, rest, 1, '"') orelse return false;
                v = rest[1..end];
                rest = rest[end + 1 ..];
            } else {
                const end = std.mem.findScalar(u8, rest, ',') orelse rest.len;
                v = rest[0..end];
                rest = rest[end..];
            }
            params[n] = .{ key, v };
            n += 1;
        }
        const get = struct {
            fn of(list: []const [2][]const u8, key: []const u8) ?[]const u8 {
                for (list) |kv| if (std.mem.eql(u8, kv[0], key)) return kv[1];
                return null;
            }
        }.of;
        const list = params[0..n];
        const colon = std.mem.findScalar(u8, credentials, ':').?;
        const user = credentials[0..colon];
        const password = credentials[colon + 1 ..];
        if (!std.mem.eql(u8, get(list, "username") orelse return false, user)) return false;
        if (!std.mem.eql(u8, get(list, "realm") orelse return false, "proxy")) return false;
        if (!std.mem.eql(u8, get(list, "nonce") orelse return false, digest_nonce)) return false;
        // curl names a request handed over whole by its path.
        const uri = if (std.mem.startsWith(u8, target, "http://")) blk: {
            const slash = std.mem.findScalarPos(u8, target, "http://".len, '/') orelse target.len;
            break :blk target[slash..];
        } else target;
        if (!std.mem.eql(u8, get(list, "uri") orelse return false, uri)) return false;
        if (!std.mem.eql(u8, get(list, "qop") orelse return false, "auth")) return false;
        const nc = get(list, "nc") orelse return false;
        const cnonce = get(list, "cnonce") orelse return false;
        const given = get(list, "response") orelse return false;
        var buf: [4][128]u8 = undefined;
        const Hashes = struct {
            fn hex(sha256: bool, out: *[128]u8, parts: []const []const u8) []const u8 {
                if (sha256) {
                    var h = std.crypto.hash.sha2.Sha256.init(.{});
                    for (parts) |part| h.update(part);
                    const d = h.finalResult();
                    const x = std.fmt.bytesToHex(d, .lower);
                    @memcpy(out[0..x.len], &x);
                    return out[0..x.len];
                }
                var h = std.crypto.hash.Md5.init(.{});
                for (parts) |part| h.update(part);
                var d: [16]u8 = undefined;
                h.final(&d);
                const x = std.fmt.bytesToHex(d, .lower);
                @memcpy(out[0..x.len], &x);
                return out[0..x.len];
            }
        };
        const sha = p.scheme == .digest_sha256;
        const ha1 = Hashes.hex(sha, &buf[0], &.{ user, ":proxy:", password });
        const ha2 = Hashes.hex(sha, &buf[1], &.{ method, ":", uri });
        const want = Hashes.hex(sha, &buf[2], &.{ ha1, ":", digest_nonce, ":", nc, ":", cnonce, ":auth:", ha2 });
        return std.mem.eql(u8, want, given);
    }

    fn serve(p: *Proxy) void {
        while (!p.stopping.load(.acquire)) {
            const stream = testing_io.accept(&p.listener, p.io) orelse return;
            if (p.stopping.load(.acquire)) return stream.close(p.io);
            p.handlers.concurrent(p.io, serveConnection, .{ p, stream }) catch stream.close(p.io);
        }
    }

    fn serveConnection(p: *Proxy, stream: Io.net.Stream) void {
        defer stream.close(p.io);
        p.handle(stream) catch {};
    }

    fn handle(p: *Proxy, client: Io.net.Stream) !void {
        const io = p.io;
        var client_read: [16 * 1024]u8 = undefined;
        var client_write: [16 * 1024]u8 = undefined;
        var from_client = client.reader(io, &client_read);
        var to_client = client.writer(io, &client_write);
        // The request's head, which fits the buffer.
        const head_len = while (true) {
            const seen = from_client.interface.buffered();
            if (std.mem.find(u8, seen, "\r\n\r\n")) |end| break end + 4;
            if (seen.len == from_client.interface.buffer.len) return error.HeadTooLong;
            try from_client.interface.fillMore();
        };
        const head = from_client.interface.buffered()[0..head_len];
        const line_end = std.mem.find(u8, head, "\r\n").?;
        std.debug.assert(head_len >= 4);
        std.debug.assert(line_end + 4 <= head_len);
        const first = head[0..line_end];
        var words = std.mem.tokenizeScalar(u8, first, ' ');
        const method = words.next() orelse return error.BadRequest;
        const target = words.next() orelse return error.BadRequest;
        try p.logHead(method, target, head);
        if (p.basic) |credentials| {
            if (!try p.authorize(credentials, method, target, head)) {
                const challenge = switch (p.scheme) {
                    .basic => "Basic realm=\"proxy\"",
                    .digest_md5 => "Digest realm=\"proxy\", nonce=\"" ++ digest_nonce ++ "\", qop=\"auth\", algorithm=MD5",
                    .digest_sha256 => "Digest realm=\"proxy\", nonce=\"" ++ digest_nonce ++ "\", qop=\"auth\", algorithm=SHA-256",
                };
                try to_client.interface.print("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{challenge});
                try to_client.interface.flush();
                return;
            }
        }

        var host_port: []const u8 = undefined;
        var rewritten: ?[]const u8 = null;
        var line_buf: [4096]u8 = undefined;
        if (std.mem.eql(u8, method, "CONNECT")) {
            host_port = target;
        } else {
            const prefix = "http://";
            if (!std.mem.startsWith(u8, target, prefix)) return error.BadRequest;
            const rest = target[prefix.len..];
            const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
            host_port = rest[0..slash];
            rewritten = try std.mem.print(&line_buf, "{s} {s} {s}", .{ method, if (slash < rest.len) rest[slash..] else "/", words.rest() });
        }
        const colon = std.mem.findScalarLast(u8, host_port, ':') orelse return error.BadRequest;
        const port = try std.fmt.parseUnsigned(u16, host_port[colon + 1 ..], 10);
        // A name that is not an address is this machine: a test names a
        // host no resolver knows, for a client to send through the proxy.
        const address = Io.net.IpAddress.parse(host_port[0..colon], port) catch try Io.net.IpAddress.parse("127.0.0.1", port);
        const upstream = try address.connect(io, .{ .mode = .stream });
        defer upstream.close(io);
        var up_read: [16 * 1024]u8 = undefined;
        var up_write: [16 * 1024]u8 = undefined;
        var from_up = upstream.reader(io, &up_read);
        var to_up = upstream.writer(io, &up_write);

        if (rewritten) |line| {
            try to_up.interface.writeAll(line);
            try to_up.interface.writeAll(head[line_end..]);
        } else {
            try to_client.interface.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
            try to_client.interface.flush();
        }
        from_client.interface.toss(head_len);
        if (rewritten == null) try p.noteTunnelStart(&from_client.interface);
        try to_up.interface.writeAll(from_client.interface.buffered());
        from_client.interface.tossBuffered();
        try to_up.interface.flush();
        try carry(io, &from_client.interface, &to_client.interface, upstream, &from_up.interface, &to_up.interface);
    }

    /// Log the request line, and a CONNECT's whole head with git's version
    /// left out of its user agent.
    fn logHead(p: *Proxy, method: []const u8, target: []const u8, head: []const u8) !void {
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        try p.log.print(p.gpa, "{s} {s}\n", .{ method, target });
        if (std.mem.eql(u8, method, "CONNECT")) {
            var lines = std.mem.splitSequence(u8, head, "\r\n");
            while (lines.next()) |line| {
                const agent = "User-Agent: git/";
                const kept = if (std.mem.startsWith(u8, line, agent)) agent else line;
                try p.connects.print(p.gpa, "{s}\n", .{kept});
            }
        }
    }

    /// Whether the head's Proxy-Authorization carries `credentials` in the
    /// proxy's scheme; what was given and the verdict go to the auth log.
    fn authorize(p: *Proxy, credentials: []const u8, method: []const u8, target: []const u8, head: []const u8) !bool {
        var expected_buf: [256]u8 = undefined;
        const encoder = std.base64.standard.Encoder;
        const encoded = encoder.encode(&expected_buf, credentials);
        var authorized = false;
        var given: []const u8 = "none";
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], "proxy-authorization")) continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.mem.startsWith(u8, value, "Basic ")) {
                given = "basic";
                if (p.scheme == .basic and std.mem.eql(u8, value["Basic ".len..], encoded)) authorized = true;
            } else if (std.mem.startsWith(u8, value, "Digest ")) {
                given = "digest";
                if (p.scheme != .basic and p.digestTaken(value, method, target, credentials)) authorized = true;
            } else given = "other";
        }
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        try p.auth_log.print(p.gpa, "{s} {s} {s}\n", .{ method, given, if (authorized) "taken" else "refused" });
        return authorized;
    }

    /// Keep what the client says first inside a tunnel, up to 512 bytes.
    fn noteTunnelStart(p: *Proxy, from_client: *Io.Reader) !void {
        while (from_client.bufferedLen() < 5) from_client.fillMore() catch break;
        const seen = from_client.buffered();
        const kept = try p.gpa.dupe(u8, seen[0..@min(seen.len, 512)]);
        p.log_mutex.lockUncancelable(p.io);
        defer p.log_mutex.unlock(p.io);
        p.tunnel_starts.append(p.gpa, kept) catch |err| {
            p.gpa.free(kept);
            return err;
        };
    }
};

/// Carry a proxy's connection both ways until the upstream ends. When the
/// client's side ends, the upstream is told so with its own end: a server
/// that closes only once its client has, as `openssl s_server` in front of
/// an object can, would otherwise hold the connection, and the client that
/// comes next, forever.
fn carry(io: Io, from_client: *Io.Reader, to_client: *Io.Writer, upstream: Io.net.Stream, from_up: *Io.Reader, to_up: *Io.Writer) !void {
    var upward = try io.concurrent(carryUp, .{ io, from_client, to_up, upstream });
    copy(from_up, to_client);
    upward.cancel(io);
}

fn carryUp(io: Io, from_client: *Io.Reader, to_up: *Io.Writer, upstream: Io.net.Stream) void {
    copy(from_client, to_up);
    upstream.shutdown(io, .send) catch {};
}

fn copy(from: *Io.Reader, to: *Io.Writer) void {
    while (true) {
        from.fillMore() catch return;
        to.writeAll(from.buffered()) catch return;
        from.tossBuffered();
        to.flush() catch return;
    }
}

/// A SOCKS4/4a/5 proxy for transport tests. Names are resolved here to the
/// fixture's loopback server; every requested address, userid and auth
/// result is recorded independently of relic's protocol implementation.
pub const SocksProxy = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    log: std.ArrayList(u8) = .empty,
    tls_tunnels: usize = 0,
    plain_tunnels: usize = 0,
    options: Options,

    pub const Options = struct {
        credential: ?struct { user: []const u8, password: []const u8 } = null,
        /// A SOCKS5 CONNECT refusal, for named-error tests.
        reply_code: u8 = 0,
        /// Send no greeting reply; the client's deadline must end it.
        stall: bool = false,
    };

    pub fn start(gpa: Allocator, io: Io, options: Options) !*SocksProxy {
        const p = try gpa.create(SocksProxy);
        errdefer gpa.destroy(p);
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        errdefer listener.deinit(io);
        p.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.socket.address.getPort(), .options = options };
        p.task = io.concurrent(serve, .{p}) catch return error.SkipZigTest;
        return p;
    }

    pub fn stop(p: *SocksProxy) void {
        p.stopping.store(true, .release);
        p.task.cancel(p.io);
        p.listener.deinit(p.io);
        p.handlers.cancel(p.io);
        p.log.deinit(p.gpa);
        p.gpa.destroy(p);
    }

    pub fn url(p: *const SocksProxy, gpa: Allocator, scheme: []const u8, userinfo: []const u8) ![]u8 {
        return gpa.print("{s}://{s}127.0.0.1:{d}", .{ scheme, userinfo, p.port });
    }

    pub fn take(p: *SocksProxy, gpa: Allocator) ![]u8 {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        defer p.log.clearRetainingCapacity();
        return gpa.dupe(u8, p.log.items);
    }

    pub fn tunnelCounts(p: *SocksProxy) struct { tls: usize, plain: usize } {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        return .{ .tls = p.tls_tunnels, .plain = p.plain_tunnels };
    }

    fn serve(p: *SocksProxy) void {
        while (!p.stopping.load(.acquire)) {
            const stream = testing_io.accept(&p.listener, p.io) orelse return;
            p.handlers.concurrent(p.io, serveConnection, .{ p, stream }) catch stream.close(p.io);
        }
    }

    fn serveConnection(p: *SocksProxy, stream: Io.net.Stream) void {
        defer stream.close(p.io);
        p.handle(stream) catch {};
    }

    fn zeroString(r: *Io.Reader, buffer: []u8) ![]const u8 {
        for (buffer, 0..) |*b, i| {
            b.* = try r.takeByte();
            if (b.* == 0) return buffer[0..i];
        }
        return error.BadRequest;
    }

    fn handle(p: *SocksProxy, client: Io.net.Stream) !void {
        const io = p.io;
        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [16 * 1024]u8 = undefined;
        var from = client.reader(io, &read_buf);
        var to = client.writer(io, &write_buf);
        const r = &from.interface;
        const w = &to.interface;
        const version = try r.takeByte();
        if (p.options.stall) {
            // Ends only when the client closes, or stop cancels the fixture.
            while (true) _ = try r.takeByte();
        }
        var user_buffer: [256]u8 = undefined;
        var password_buffer: [255]u8 = undefined;
        var host_buffer: [256]u8 = undefined;
        var user: []const u8 = "";
        var host: []const u8 = "";
        var kind: []const u8 = "";
        var port: u16 = 0;
        var accepted = true;
        var four_a = false;
        if (version == 4) {
            if (try r.takeByte() != 1) return error.BadRequest;
            port = try r.takeInt(u16, .big);
            var address: [4]u8 = undefined;
            try r.readSliceAll(&address);
            user = try zeroString(r, &user_buffer);
            four_a = address[0] == 0 and address[1] == 0 and address[2] == 0 and address[3] != 0;
            if (four_a) {
                kind = "name";
                host = try zeroString(r, &host_buffer);
            } else {
                kind = "ipv4";
                host = try std.mem.print(&host_buffer, "{d}.{d}.{d}.{d}", .{ address[0], address[1], address[2], address[3] });
            }
            if (p.options.credential) |c| accepted = std.mem.eql(u8, user, c.user);
        } else if (version == 5) {
            const count = try r.takeByte();
            var methods: [255]u8 = undefined;
            try r.readSliceAll(methods[0..count]);
            const method: u8 = if (p.options.credential != null) 2 else 0;
            if (std.mem.findScalar(u8, methods[0..count], method) == null) {
                try w.writeAll(&.{ 5, 255 });
                try w.flush();
                return;
            }
            try w.writeAll(&.{ 5, method });
            try w.flush();
            if (method == 2) {
                if (try r.takeByte() != 1) return error.BadRequest;
                const user_len = try r.takeByte();
                try r.readSliceAll(user_buffer[0..user_len]);
                user = user_buffer[0..user_len];
                const password_len = try r.takeByte();
                try r.readSliceAll(password_buffer[0..password_len]);
                const c = p.options.credential.?;
                accepted = std.mem.eql(u8, user, c.user) and std.mem.eql(u8, password_buffer[0..password_len], c.password);
                try w.writeAll(&.{ 1, if (accepted) @as(u8, 0) else 1 });
                try w.flush();
                if (!accepted) return;
            }
            if (try r.takeByte() != 5 or try r.takeByte() != 1 or try r.takeByte() != 0) return error.BadRequest;
            switch (try r.takeByte()) {
                1 => {
                    kind = "ipv4";
                    var address: [4]u8 = undefined;
                    try r.readSliceAll(&address);
                    host = try std.mem.print(&host_buffer, "{d}.{d}.{d}.{d}", .{ address[0], address[1], address[2], address[3] });
                },
                3 => {
                    kind = "name";
                    const len = try r.takeByte();
                    try r.readSliceAll(host_buffer[0..len]);
                    host = host_buffer[0..len];
                },
                4 => {
                    kind = "ipv6";
                    var address: [16]u8 = undefined;
                    try r.readSliceAll(&address);
                    host = try std.mem.print(&host_buffer, "{f}", .{Io.net.Ip6Address{ .bytes = address, .port = 0 }});
                },
                else => return error.BadRequest,
            }
            port = try r.takeInt(u16, .big);
        } else return error.BadRequest;
        {
            p.mutex.lockUncancelable(io);
            defer p.mutex.unlock(io);
            try p.log.print(p.gpa, "socks{d}{s} {s} {s}:{d} user={s} {s}\n", .{ version, if (four_a) "a" else "", kind, host, port, user, if (accepted) "taken" else "refused" });
        }
        if (version == 4) {
            try w.writeAll(&.{ 0, if (accepted) @as(u8, 90) else 93, 0, 0, 0, 0, 0, 0 });
        } else {
            try w.writeAll(&.{ 5, p.options.reply_code, 0, 1, 127, 0, 0, 1, 0, 0 });
        }
        try w.flush();
        if (!accepted or p.options.reply_code != 0) return;
        // All upstreams are servers the test owns, even for .invalid names.
        const upstream = try (try Io.net.IpAddress.parse("127.0.0.1", port)).connect(io, .{ .mode = .stream });
        defer upstream.close(io);
        var up_read: [16 * 1024]u8 = undefined;
        var up_write: [16 * 1024]u8 = undefined;
        var from_up = upstream.reader(io, &up_read);
        var to_up = upstream.writer(io, &up_write);
        while (r.bufferedLen() < 2) try r.fillMore();
        {
            const bytes = r.buffered();
            p.mutex.lockUncancelable(io);
            defer p.mutex.unlock(io);
            if (bytes[0] == 0x16 and bytes[1] == 0x03) p.tls_tunnels += 1 else p.plain_tunnels += 1;
        }
        try to_up.interface.writeAll(r.buffered());
        r.tossBuffered();
        try to_up.interface.flush();
        try carry(io, r, w, upstream, &from_up.interface, &to_up.interface);
    }
};

/// A server behind a proxy in the proxies' own tests: it reads each
/// connection to its end, and only then says how many bytes came and
/// closes, as a server that waits for its client's end does.
const Counter = struct {
    io: Io,
    listener: Io.net.Server,
    task: Io.Future(void) = undefined,
    connections: Io.Group = .init,

    fn start(c: *Counter, io: Io) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        c.* = .{ .io = io, .listener = try address.listen(io, .{}) };
        errdefer c.listener.deinit(io);
        c.task = io.concurrent(serve, .{c}) catch return error.SkipZigTest;
    }

    fn stop(c: *Counter) void {
        c.task.cancel(c.io);
        c.listener.deinit(c.io);
        c.connections.cancel(c.io);
    }

    fn port(c: *const Counter) u16 {
        return c.listener.socket.address.getPort();
    }

    fn serve(c: *Counter) void {
        while (true) {
            const stream = testing_io.accept(&c.listener, c.io) orelse return;
            c.connections.concurrent(c.io, answer, .{ c.io, stream }) catch stream.close(c.io);
        }
    }

    fn answer(io: Io, stream: Io.net.Stream) void {
        defer stream.close(io);
        var read_buffer: [256]u8 = undefined;
        var write_buffer: [64]u8 = undefined;
        var from = stream.reader(io, &read_buffer);
        var to = stream.writer(io, &write_buffer);
        const heard = from.interface.discardRemaining() catch return;
        to.interface.print("heard {d} bytes", .{heard}) catch return;
        to.interface.flush() catch return;
    }
};

/// A client's tunnel to a port on 127.0.0.1 through a proxy, opened in
/// place: its buffers are its own.
const Tunnel = struct {
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    read_buffer: [1024]u8,
    write_buffer: [1024]u8,

    const How = enum { connect, socks4 };

    /// Ask `proxy_port` for a tunnel to `port`, with `CONNECT` or SOCKS4,
    /// and read its yes.
    fn open(t: *Tunnel, io: Io, how: How, proxy_port: u16, port: u16) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", proxy_port);
        t.io = io;
        t.stream = try address.connect(io, .{ .mode = .stream });
        errdefer t.stream.close(io);
        t.reader = t.stream.reader(io, &t.read_buffer);
        t.writer = t.stream.writer(io, &t.write_buffer);
        const r = &t.reader.interface;
        const w = &t.writer.interface;
        switch (how) {
            .connect => {
                try w.print("CONNECT 127.0.0.1:{d} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ port, port });
                try w.flush();
                try std.testing.expectEqualStrings("HTTP/1.1 200 Connection established\r\n", try r.takeDelimiterInclusive('\n'));
                try std.testing.expectEqualStrings("\r\n", try r.takeDelimiterInclusive('\n'));
            },
            .socks4 => {
                try w.writeAll(&.{ 4, 1 });
                try w.writeInt(u16, port, .big);
                try w.writeAll(&.{ 127, 0, 0, 1, 0 });
                try w.flush();
                try expect.equalSlices(u8, &.{ 0, 90, 0, 0, 0, 0, 0, 0 }, try r.takeArray(8));
            },
        }
    }

    /// Send `bytes`, then end the client's side and read the answer to
    /// its end. The result is the caller's.
    fn finish(t: *Tunnel, gpa: Allocator, bytes: []const u8) ![]u8 {
        try t.writer.interface.writeAll(bytes);
        try t.writer.interface.flush();
        try t.stream.shutdown(t.io, .send);
        return t.reader.interface.allocRemaining(gpa, .limited(64));
    }
};

/// The test proxies, each with how a client asks it for a tunnel.
const Proxies = struct {
    proxy: *Proxy,
    socks: *SocksProxy,

    fn start(gpa: Allocator, io: Io) !Proxies {
        const proxy = try Proxy.start(gpa, io, null);
        errdefer proxy.stop();
        return .{ .proxy = proxy, .socks = try SocksProxy.start(gpa, io, .{}) };
    }

    fn stop(p: Proxies) void {
        p.socks.stop();
        p.proxy.stop();
    }

    fn each(p: Proxies) [2]struct { Tunnel.How, u16 } {
        return .{ .{ .connect, p.proxy.port }, .{ .socks4, p.socks.port } };
    }
};

test "a tunnel through the test proxies carries the client's end to the upstream, which answers only once it has it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var counter: Counter = undefined;
    try counter.start(io);
    defer counter.stop();
    const proxies = try Proxies.start(gpa, io);
    defer proxies.stop();
    for (proxies.each()) |via| {
        var tunnel: Tunnel = undefined;
        try tunnel.open(io, via[0], via[1], counter.port());
        defer tunnel.stream.close(io);
        const said = try tunnel.finish(gpa, "hello");
        defer gpa.free(said);
        try std.testing.expectEqualStrings("heard 5 bytes", said);
    }
}

test "a tunnel the test proxies hold open keeps no client after it waiting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var counter: Counter = undefined;
    try counter.start(io);
    defer counter.stop();
    const proxies = try Proxies.start(gpa, io);
    defer proxies.stop();
    for (proxies.each()) |via| {
        var held: Tunnel = undefined;
        try held.open(io, via[0], via[1], counter.port());
        defer held.stream.close(io);
        try held.writer.interface.writeAll("held open");
        try held.writer.interface.flush();
        var next: Tunnel = undefined;
        try next.open(io, via[0], via[1], counter.port());
        defer next.stream.close(io);
        const next_said = try next.finish(gpa, "next one");
        defer gpa.free(next_said);
        try std.testing.expectEqualStrings("heard 8 bytes", next_said);
        const held_said = try held.finish(gpa, "");
        defer gpa.free(held_said);
        try std.testing.expectEqualStrings("heard 9 bytes", held_said);
    }
}
