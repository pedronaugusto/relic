//! Running a person's programs: hooks, filters, credential helpers, `ssh`,
//! `gpg`.
//!
//! This is the only file in the library that starts a process, and it starts
//! one only through `Programs`, which the caller hands in. A caller that
//! hands in none gets what relic did before it ran anything: a setting that
//! would run a program is a named refusal, and a hook is not run. What a
//! program starts from is the caller's environment, never one relic reads for
//! itself, because the library has none of its own.
//!
//! A command read from a configuration file — `filter.<name>.clean`,
//! `credential.helper`, `core.sshCommand` — is a command line, and git runs
//! it the way a shell reads it when it holds anything a shell would
//! interpret, and directly otherwise; `Invocation.shell` does the same. Not
//! every program named in the configuration is a command line: git runs
//! `gpg.program` and its per-format siblings directly, as the path of one
//! program, so a path with a space in it works and a pipeline does not, and
//! `gpg.ssh.defaultKeyCommand` is split into words with no shell at all. A
//! hook is a file and runs directly. A program run directly that the system
//! does not know how to run, a script with no `#!` line, is run by `sh`, as
//! git's `start_command` has it. Running a command line needs `sh`, which is
//! every Unix's and which git for Windows installs. On Windows a
//! program run directly that is a script is started as git for Windows
//! starts one: through the interpreter its `#!` line names.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const suite = @import("../testing/helpers.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const conduit = @import("conduit");
const program_input = @import("input.zig");
const airlock = @import("airlock");
pub const Child = conduit.Child;
/// What a program's pipe holds now, read without waiting for more: once the
/// program has ended, the rest of what it wrote, even while something it
/// started still holds the pipe open.
pub const readAvailable = conduit.readAvailable;
pub const Term = conduit.Term;

/// The permission to run programs, and the environment they start from.
pub const Programs = struct {
    /// Usually the process's own, `std.process.Init.environ_map`. It is
    /// read, never changed.
    environ: *const Environ.Map,
    /// Names taken out of every program's environment, before its own
    /// `Invocation.unset` and `set`: git for Windows' `core.unsetenvvars`,
    /// which `Repository.programs` fills from the configuration.
    unset: []const []const u8 = &.{},
    /// Override process creation for every program relic runs. The hook
    /// receives the fully prepared argv, environment, cwd and streams, and
    /// is called again with `sh` before the argv where it answers
    /// `error.InvalidExe`, which a script with no `#!` line gives on POSIX.
    /// Supply `terminate` as well when a timeout must end descendants.
    spawn: ?*SpawnHook = null,
};

/// A caller-owned process launcher, used for hooks, filters and helpers: a
/// node its owner embeds, found again from the node by `@fieldParentPtr`.
pub const SpawnHook = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// `options` borrows the prepared command and environment for this
        /// call; spawn the child before returning rather than retaining
        /// them.
        start: *const fn (hook: *SpawnHook, gpa: Allocator, io: Io, options: Child.SpawnOptions) Child.SpawnError!Child,
        /// Called on cleanup after normal completion too, as well as on
        /// timeout and error paths. It must reap or kill the child; when
        /// absent, relic ends it through conduit. In `run` the child is
        /// already reaped by then: on a timeout conduit has killed it, and
        /// the hook ends what it left.
        terminate: ?*const fn (hook: *SpawnHook, io: Io, child: *Child) void = null,
    };

    pub fn start(hook: *SpawnHook, gpa: Allocator, io: Io, options: Child.SpawnOptions) Child.SpawnError!Child {
        return hook.vtable.start(hook, gpa, io, options);
    }
};

/// One variable set for a program on top of the environment it starts
/// from.
pub const Var = struct {
    name: []const u8,
    value: []const u8,
};

/// Where a program starts. The directory is borrowed for the launch.
pub const Cwd = union(enum) { inherit, path: []const u8, dir: aegis.own.Unowned(Io.Dir) };

pub const Invocation = struct {
    /// The program and its arguments. With `shell`, the first is a command
    /// line and the rest are its arguments.
    argv: []const []const u8,
    /// Read `argv[0]` as git reads a configured command.
    shell: bool = false,
    cwd: Cwd = .inherit,
    /// Set on top of `Programs.environ`, after `unset`.
    set: []const Var = &.{},
    /// Removed from it: git clears a repository's own variables before it
    /// runs a program in another one.
    unset: []const []const u8 = &.{},
    /// Where the program's diagnostics go. A hook's reach the person, as
    /// git's do; a helper's are the caller's to show. `to_stdout` is the
    /// shell's `2>&1`: wherever standard output goes, one stream with it in
    /// the order the program wrote them.
    stderr: enum { capture, inherit, ignore, to_stdout } = .capture, // an option
    /// A captured standard error that the caller reads on a task of its
    /// own, cancels once the program has ended, and finishes with
    /// `readAvailable`, as a conversation's `Tail` does: its end here takes
    /// synchronous reads (conduit's `SpawnOptions.synchronous_reads`), so
    /// the cancel loses no byte. Such a program is not for `run`, which
    /// conduit refuses it.
    stderr_on_own_task: bool = false,
    /// `stderr_on_own_task`, of a captured standard output.
    stdout_on_own_task: bool = false,
    /// Where the program's standard output goes. `to_stderr` is this
    /// process's own standard error, which is where git sends most hooks'
    /// output so that it never mixes with what git itself prints; `inherit`
    /// is this process's standard output, where `pre-push`'s goes.
    stdout: enum { capture, inherit, to_stderr, ignore } = .capture,
};

pub const Error = error{
    /// The program's output passed `RunOptions`.
    OutputTooLong,
} || std.process.SpawnError || Child.SpawnError || Child.OutputError || Child.ExchangeError || Child.ExchangeIntoError || conduit.InputWriter.StartError ||
    conduit.InputWriter.QueueError || Io.Timeout.Error || Io.Dir.RealPathError || Io.File.Reader.Error;

pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    term: Term,
    /// Empty unless `Invocation.stdout` is `.capture`.
    stdout: []u8,
    /// Empty unless `Invocation.stderr` is `.capture`.
    stderr: []u8,

    /// Whether it exited with status zero.
    pub fn succeeded(outcome: Outcome) bool {
        return switch (outcome.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    pub fn deinit(outcome: *Outcome, gpa: Allocator) void {
        gpa.free(outcome.stdout);
        gpa.free(outcome.stderr);
        outcome.* = undefined;
    }
};

pub const RunOptions = struct {
    /// Bytes written to standard input before it closes.
    input: []const u8 = "",
    /// The most standard output kept, each stream alike.
    output: Io.Limit = .unlimited,
    /// One deadline for input, output, the exit status and cleanup.
    timeout: Io.Timeout = .none,
};

/// Run a program to its end: `input` on its standard input, which then
/// closes, and its output collected. The input is written while the output
/// is read, so neither side waits on a full pipe, and one deadline covers
/// the input, the output, the exit status and cleanup: conduit's
/// `Child.exchange`, which also serializes every allocation it makes on
/// `gpa`.
pub fn run(
    gpa: Allocator,
    io: Io,
    programs: Programs,
    invocation: Invocation,
    options: RunOptions,
) Self.Error!Outcome {
    var started = try start(gpa, io, programs, invocation);
    defer started.deinit(io);
    // A program that ends without reading all of its input is no error, as
    // git has it: conduit does not report the closed pipe.
    var output = try started.child.exchange(gpa, io, options.input, exchangeOptions(options));
    defer output.deinit();
    try finished(output.timedOut(), output.stdoutTruncated() or output.stderrTruncated());
    return .{ .term = output.term(), .stdout = output.takeStdout(), .stderr = output.takeStderr() };
}

/// `run`, with what the program writes on each captured stream written into
/// `sinks` as it is read, straight into each writer's buffer: conduit's
/// `Child.exchangeInto`. A writer over storage wiped when it is let go keeps
/// what a credential helper prints out of any other memory. A stream that is
/// not captured leaves its writer untouched.
pub fn runInto(
    gpa: Allocator,
    io: Io,
    programs: Programs,
    invocation: Invocation,
    options: IntoOptions,
) Self.Error!Term {
    var started = try start(gpa, io, programs, invocation);
    defer started.deinit(io);
    const ended = try started.child.exchangeInto(io, options.run.input, options.sinks, exchangeOptions(options.run));
    try finished(ended.timed_out, ended.stdout_truncated or ended.stderr_truncated);
    return ended.term;
}

/// What `runInto` takes: where the output goes, and `run`'s options.
pub const IntoOptions = struct {
    sinks: Child.Sinks,
    run: RunOptions = .{},
};

fn exchangeOptions(options: RunOptions) Child.ExchangeOptions {
    return .{
        .max_bytes = .fromRaw(options.output.toInt() orelse std.math.maxInt(usize)),
        .timeout = options.timeout,
    };
}

/// A run's end as `RunOptions` has it: one that ran out of time, or wrote more
/// than it allows, is an error.
fn finished(timed_out: bool, truncated: bool) Self.Error!void {
    if (timed_out) return error.Timeout;
    if (truncated) return error.OutputTooLong;
}

/// A program running with its standard input and output as pipes, for a
/// conversation rather than one exchange: a long-running filter, a
/// transport over `ssh`.
pub const Running = struct {
    pub const Error = ErrorNamespace.Error;

    child: Child,
    spawn: ?*SpawnHook,
    terminated: bool = false,
    /// Why `kill` could not confirm the program ended, or `null`: `kill`
    /// cannot fail its caller, which is most often a cleanup path, so a
    /// caller that must know the program is gone reads this after it.
    kill_failure: ?Child.KillWaitError = null,
    environ: Environ.Map,
    line: CommandLine,
    gpa: Allocator,

    /// Close standard input, then wait for its end.
    pub fn wait(running: *Running, io: Io) Child.WaitError!Term {
        running.child.closeStdin(io);
        const term = try running.child.wait(io);
        return term;
    }

    /// As `wait`, for no longer than `timeout`: `null` once that has passed,
    /// with the program still running and still the caller's to end.
    pub fn waitTimeout(running: *Running, io: Io, timeout: Io.Timeout) Child.WaitTimeoutError!?Term {
        running.child.closeStdin(io);
        return running.child.waitTimeout(io, timeout);
    }

    /// The caller's termination policy, or conduit's immediate kill and reap.
    pub fn kill(running: *Running, io: Io) void {
        if (running.terminated) return;
        running.terminated = true;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (running.spawn) |hook| {
            if (hook.vtable.terminate) |terminate| {
                terminate(hook, io, &running.child);
                return;
            }
        }
        if (running.child.killWait(io, .zero)) |_| {} else |err| {
            running.kill_failure = err;
        }
    }

    /// Stop it if it is still running and release everything.
    pub fn deinit(running: *Running, io: Io) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        running.kill(io);
        running.child.deinit(io);
        running.environ.deinit();
        running.line.deinit(running.gpa);
        running.* = undefined;
    }
};

/// Start a program with piped standard input, and its standard output a
/// pipe unless `Invocation.stdout` sends it elsewhere.
pub fn start(gpa: Allocator, io: Io, programs: Programs, invocation: Invocation) Self.Error!Running {
    var environ = try programs.environ.clone(gpa);
    errdefer environ.deinit();
    // conduit's rule for an override: a later one wins, and a removal is
    // not an empty value
    for (programs.unset) |name| try conduit.environ.apply(&environ, &.{.{ .name = name, .value = null }});
    for (invocation.unset) |name| try conduit.environ.apply(&environ, &.{.{ .name = name, .value = null }});
    for (invocation.set) |v| try conduit.environ.apply(&environ, &.{.{ .name = v.name, .value = v.value }});

    var line: CommandLine = try .init(gpa, invocation);
    errdefer line.deinit(gpa);
    // Windows looks for a bare name in this executable's directory and the
    // current one before `PATH`, where a working tree may have put one;
    // git for Windows looks in `PATH` alone, and so does this.
    if (builtin.target.os.tag == .windows and isBare(line.argv[0])) {
        line.program = try lookupOnPath(gpa, io, pathOf(&environ), line.argv[0]) orelse return error.FileNotFound;
        line.argv[0] = line.program;
    }
    // git for Windows' `mingw_spawnvpe`: a script, which Windows cannot
    // start, is handed to the interpreter its `#!` line names, looked for
    // on `PATH` by its base name, as that interpreter's first argument.
    if (builtin.target.os.tag == .windows) {
        var head: [program_input.Limit.interpreter.bytes()]u8 = undefined;
        if (try interpreterOf(io, line.argv[0], &head)) |name| {
            const found = try lookupOnPath(gpa, io, pathOf(&environ), name) orelse return error.FileNotFound;
            try line.runThrough(gpa, found);
        }
    }

    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd: ?[]const u8 = switch (invocation.cwd) {
        .inherit => null,
        .path => |path| path,
        .dir => |dir| cwd_buffer[0..try dir.get().realPath(io, &cwd_buffer)],
    };
    // Keep the default descendant policy: git helpers may deliberately leave
    // a credential-cache daemon running after their normal, reaped exit.
    var options: Child.SpawnOptions = .{
        .argv = line.argv,
        .cwd = cwd,
        .environ = &environ,
        .stdio = .{ .streams = .{
            .stdin = .pipe,
            .stdout = switch (invocation.stdout) {
                .capture => .pipe,
                .inherit => .inherit,
                .to_stderr => .{ .file = .of(Io.File.stderr()) },
                .ignore => .ignore,
            },
            .stderr = switch (invocation.stderr) {
                .capture => .pipe,
                .inherit => .inherit,
                .ignore => .ignore,
                .to_stdout => .stdout,
            },
        } },
        .synchronous_reads = .{
            .stdout = invocation.stdout == .capture and invocation.stdout_on_own_task,
            .stderr = invocation.stderr == .capture and invocation.stderr_on_own_task,
        },
    };
    const child = spawnChild(gpa, io, programs, options) catch |err| again: {
        // git's `start_command` on `ENOEXEC`, for a script with no `#!` line.
        if (builtin.target.os.tag == .windows or err != error.InvalidExe) return err;
        // `sh` looks for a bare name in the directory it starts in first.
        if (isBare(line.argv[0])) {
            line.program = try lookupOnPath(gpa, io, pathOf(&environ), line.argv[0]) orelse return err;
            line.argv[0] = line.program;
        }
        try line.runThrough(gpa, try gpa.dupe(u8, "sh"));
        options.argv = line.argv;
        break :again try spawnChild(gpa, io, programs, options);
    };
    return .{ .child = child, .spawn = programs.spawn, .environ = environ, .line = line, .gpa = gpa };
}

fn spawnChild(gpa: Allocator, io: Io, programs: Programs, options: Child.SpawnOptions) Child.SpawnError!Child {
    return if (programs.spawn) |hook| hook.start(gpa, io, options) else Child.spawn(gpa, io, options);
}

/// A program fed while its input is still being made, for input too long to
/// gather first: what is written to `interface` goes to its standard input a
/// buffer at a time, and what it writes meanwhile goes to the caller's
/// `Sinks`, so neither side waits on a full pipe and neither stream is ever
/// held whole. The sinks are written on the calling task alone, and nothing
/// is allocated on another, so an allocator behind them need not be
/// thread-safe.
///
/// `start` fills it in where it stands; it must not move after that. A write
/// that fails is `error.WriteFailed`, as every writer's is, and `finish`
/// says why.
pub const Fed = struct {
    pub const Error = ErrorNamespace.Error;

    interface: Io.Writer,
    io: Io,
    gpa: Allocator,
    running: Running,
    buffers: []u8,
    stdout: Stream,
    stderr: Stream,
    select: Io.Select(Event),
    events: [3]Event,
    /// Why nothing more is written, once something failed.
    failure: ?Self.Error,

    const piece = 64 * 1024;

    const Event = union(enum) {
        fed: Io.File.Writer.Error!void,
        stdout: Io.File.ReadStreamingError!usize,
        stderr: Io.File.ReadStreamingError!usize,
        ended: Child.WaitError!Term,
    };

    /// One of the program's output streams, read a buffer at a time.
    const Stream = struct {
        state: enum { idle, reading, ended },
        file: ?aegis.own.Unowned(Io.File),
        sink: *Io.Writer,
        buffer: []u8,

        fn init(file: ?Io.File, sink: *Io.Writer, buffer: []u8) Stream {
            return .{ .state = if (file == null) .ended else .idle, .file = if (file) |f| .of(f) else null, .sink = sink, .buffer = buffer };
        }

        fn took(s: *Stream, result: Io.File.ReadStreamingError!usize) Self.Error!void {
            s.state = .idle;
            const n = result catch |err| switch (err) {
                error.EndOfStream => {
                    s.state = .ended;
                    return;
                },
                else => |e| return e,
            };
            try s.sink.writeAll(s.buffer[0..n]);
        }

        /// What the pipe still holds of an ended program, without waiting
        /// for whatever else holds it open, and never more than a pipe
        /// holds, however fast that writes.
        fn rest(s: *Stream, io: Io) Self.Error!void {
            var left: usize = pipe_holds;
            while (s.state != .ended and left != 0) {
                const n = readAvailable(io, s.file.?.get(), s.buffer) catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.EmptyBuffer => aegis.assert.never("a stream's buffer has room"),
                    else => |e| return e,
                };
                if (n == 0) return;
                try s.sink.writeAll(s.buffer[0..n]);
                left -|= n;
            }
        }

        /// The most a pipe holds unread: Linux's sixteen pages, of 64 KiB
        /// where they are largest.
        const pipe_holds = 1024 * 1024;
    };

    /// How the program ended.
    pub const Ended = struct {
        term: Term,
        /// It closed its input, or ended, before taking all of it.
        unread: bool,
    };

    /// What `start` runs, and where its output goes.
    pub const StartInputs = struct {
        invocation: Invocation,
        /// A stream `invocation` does not capture leaves its sink untouched.
        sinks: Child.Sinks,
    };

    /// Start the program.
    pub fn start(f: *Fed, gpa: Allocator, io: Io, programs: Programs, inputs: StartInputs) Self.Error!void {
        const buffers = try gpa.alloc(u8, 3 * piece);
        errdefer gpa.free(buffers);
        // Each stream is read on a task of its own, canceled once the program
        // has ended.
        var alone = inputs.invocation;
        alone.stdout_on_own_task = true;
        alone.stderr_on_own_task = true;
        const running = try Self.start(gpa, io, programs, alone);
        f.* = .{
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffers[0..piece] },
            .io = io,
            .gpa = gpa,
            .running = running,
            .buffers = buffers,
            .stdout = .init(running.child.stdoutFile(), inputs.sinks.stdout, buffers[piece..][0..piece]),
            .stderr = .init(running.child.stderrFile(), inputs.sinks.stderr, buffers[2 * piece ..][0..piece]),
            .select = undefined,
            .events = undefined,
            .failure = null,
        };
        f.select = .init(io, &f.events);
    }

    /// Hand over what is still buffered, close the program's input and wait
    /// for its end, the rest of its output written to the sinks and those
    /// flushed. Something the program started and left running is not waited
    /// for, though it holds a stream open. An error a write met before is
    /// returned here; a program that stopped reading is not one, and
    /// `Ended.unread` says so.
    pub fn finish(f: *Fed) Self.Error!Ended {
        f.interface.flush() catch aegis.assert.invariant(f.failure != null, "a write that failed said why");
        const unread = if (f.failure) |err| switch (err) {
            error.BrokenPipe => true,
            else => return err,
        } else false;
        try f.select.concurrent(.ended, Running.wait, .{ &f.running, f.io });
        const term = while (true) {
            try f.read();
            switch (try f.select.await()) {
                .fed => aegis.assert.never("every piece fed was waited for"),
                .ended => |result| break try result,
                inline .stdout, .stderr => |result, stream| try @field(f, @tagName(stream)).took(result),
            }
        };
        // All the program wrote is in its pipes by now. A read still waiting
        // is canceled, which loses nothing it had read, and the rest is read
        // here.
        while (f.select.cancel()) |event| switch (event) {
            .fed, .ended => aegis.assert.never("both were waited for"),
            inline .stdout, .stderr => |result, stream| @field(f, @tagName(stream)).took(result) catch |err| switch (err) {
                error.Canceled => {},
                else => |e| return e,
            },
        };
        for ([_]*Stream{ &f.stdout, &f.stderr }) |stream| {
            if (stream.file == null) continue;
            try stream.rest(f.io);
            try stream.sink.flush();
        }
        return .{ .term = term, .unread = unread };
    }

    /// Stop the program if it is still running and release everything.
    pub fn deinit(f: *Fed) void {
        f.select.cancelDiscard();
        f.running.deinit(f.io);
        f.gpa.free(f.buffers);
        f.* = undefined;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const f: *Fed = @alignCast(@fieldParentPtr("interface", w));
        if (w.end != 0) {
            try f.feed(w.buffer[0..w.end]);
            w.end = 0;
            return 0;
        }
        for (data[0 .. data.len - 1]) |bytes| {
            if (bytes.len == 0) continue;
            try f.feed(bytes);
            return bytes.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len == 0 or splat == 0) return 0;
        if (pattern.len > w.buffer.len) {
            try f.feed(pattern);
            return pattern.len;
        }
        // The pattern repeated is gathered, for the next call to hand over.
        const count = @min(splat, w.buffer.len / pattern.len);
        for (0..count) |i| @memcpy(w.buffer[i * pattern.len ..][0..pattern.len], pattern);
        w.end = count * pattern.len;
        return w.end;
    }

    fn feed(f: *Fed, bytes: []const u8) Io.Writer.Error!void {
        if (f.failure != null) return error.WriteFailed;
        f.feedReading(bytes) catch |err| {
            f.failure = err;
            // `bytes` is the caller's again, so nothing may still write it.
            // A program that stopped reading leaves only reads waiting, whose
            // bytes `finish` still wants.
            if (err != error.BrokenPipe) f.select.cancelDiscard();
            return error.WriteFailed;
        };
    }

    /// Write `bytes` to the program, reading what it writes until it has
    /// taken them.
    fn feedReading(f: *Fed, bytes: []const u8) Self.Error!void {
        try f.select.concurrent(.fed, writeAll, .{ f.io, f.running.child.stdinFile().?, bytes });
        while (true) {
            try f.read();
            switch (try f.select.await()) {
                .fed => |result| return result,
                .ended => aegis.assert.never("the program's end is waited for once it is fed"),
                inline .stdout, .stderr => |result, stream| try @field(f, @tagName(stream)).took(result),
            }
        }
    }

    /// A read of each open stream, where none is waiting.
    fn read(f: *Fed) Io.ConcurrentError!void {
        inline for (.{ .stdout, .stderr }) |name| {
            const stream = &@field(f, @tagName(name));
            if (stream.state == .idle) {
                try f.select.concurrent(name, program_input.arrived, .{ f.io, stream.file.?.get(), stream.buffer });
                stream.state = .reading;
            }
        }
    }

    /// Every byte, with a look at cancelation where a write makes no
    /// progress, which std's own loop leaves out.
    fn writeAll(io: Io, file: Io.File, bytes: []const u8) Io.File.Writer.Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = try file.writeStreaming(io, &.{}, &.{rest}, 1);
            if (n == 0) try Io.checkCancel(io);
            rest = rest[n..];
        }
    }
};

/// The argv a process is started with. A command line with nothing a shell
/// interprets runs directly; otherwise `sh -c '<line> "$@"' '<line>' args…`,
/// which is git's own spelling, so its arguments reach it as arguments and
/// never as text the shell reads again. `Running` keeps it for as long as
/// the program runs.
pub const CommandLine = struct {
    argv: [][]const u8,
    /// The `<line> "$@"` the argv points into, or empty.
    owned: []const u8 = "",
    /// The program `argv[0]` was found at, when it was looked up here.
    program: []const u8 = "",
    /// The interpreter a script runs through, when it was looked up here.
    interpreter: []const u8 = "",

    fn init(gpa: Allocator, invocation: Invocation) Allocator.Error!CommandLine {
        const argv = invocation.argv;
        aegis.assert.invariant(argv.len > 0, "an invocation names the program it runs");
        if (!invocation.shell or !needsShell(argv[0])) return .{ .argv = try gpa.dupe([]const u8, argv) };
        const out = try gpa.alloc([]const u8, argv.len + 3);
        errdefer gpa.free(out);
        const owned = if (argv.len > 1) try gpa.print("{s} \"$@\"", .{argv[0]}) else "";
        out[0] = "sh";
        out[1] = "-c";
        out[2] = if (argv.len > 1) owned else argv[0];
        @memcpy(out[3..], argv);
        return .{ .argv = out, .owned = owned };
    }

    /// The argv run through `interpreter`, which becomes the line's.
    fn runThrough(line: *CommandLine, gpa: Allocator, interpreter: []u8) Allocator.Error!void {
        errdefer gpa.free(interpreter);
        const argv = try gpa.alloc([]const u8, line.argv.len + 1);
        argv[0] = interpreter;
        @memcpy(argv[1..], line.argv);
        gpa.free(line.argv);
        line.argv = argv;
        line.interpreter = interpreter;
    }

    fn deinit(line: CommandLine, gpa: Allocator) void {
        gpa.free(line.argv);
        gpa.free(line.owned);
        gpa.free(line.program);
        gpa.free(line.interpreter);
    }
};

/// git for Windows' `parse_interpreter`: the interpreter the `#!` line of
/// the file at `path` names, by its base name and without its options, read
/// from its first bytes into `head`; `null` for a `.exe`, a file that cannot
/// be read, or anything else.
fn interpreterOf(io: Io, path: []const u8, head: *[program_input.Limit.interpreter.bytes()]u8) Io.Cancelable!?[]const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".exe")) return null;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer file.close(io);
    const text = program_input.head(io, file, .interpreter, head) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return parseInterpreter(text);
}

fn parseInterpreter(head: []const u8) ?[]const u8 {
    if (head.len < 4 or head[0] != '#' or head[1] != '!') return null;
    const end = std.mem.findAny(u8, head, "\r\n") orelse return null;
    const line = head[2..end];
    // The last `/`, else the last `\\`.
    const slash = std.mem.findScalarLast(u8, line, '/') orelse std.mem.findScalarLast(u8, line, '\\') orelse return null;
    const rest = line[slash + 1 ..];
    const space = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    return rest[0..space];
}

/// Whether `name` is a program to be looked for rather than a path: no
/// separator of either kind and no drive.
fn isBare(name: []const u8) bool {
    return std.mem.findAny(u8, name, "/\\:") == null;
}

/// The `PATH` of an environment, whatever the case of its name, as Windows
/// spells it either way.
fn pathOf(environ: *const Environ.Map) ?[]const u8 {
    if (environ.get("PATH")) |value| return value;
    for (environ.keys(), environ.values()) |key, value| {
        if (std.ascii.eqlIgnoreCase(key, "PATH")) return value;
    }
    return null;
}

/// git's `path_lookup`: the first entry of `path` holding `name` -- on
/// Windows `name.exe`, then `name`; elsewhere a `name` that may be run, as
/// `locate_in_PATH` has it -- and nowhere else: not the current
/// directory, which is often a working tree someone else wrote. An empty
/// entry is skipped. The result is `gpa`'s; `null` when no entry has it.
pub fn lookupOnPath(gpa: Allocator, io: Io, path: ?[]const u8, name: []const u8) (Allocator.Error || Io.Cancelable)!?[]u8 {
    const list = path orelse return null;
    const windows = builtin.target.os.tag == .windows;
    const has_exe = name.len >= 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".exe");
    var entries = std.mem.splitScalar(u8, list, std.Io.Dir.path.delimiter);
    while (entries.next()) |raw| {
        const dir = if (windows) std.mem.trim(u8, raw, "\"") else raw;
        if (dir.len == 0) continue;
        for ([_]bool{ true, false }) |with_exe| {
            if (with_exe and (!windows or has_exe)) continue;
            const candidate = try gpa.print("{s}{c}{s}{s}", .{ dir, std.Io.Dir.path.sep, name, if (with_exe) ".exe" else "" });
            // airlock's, as `name` and `path` come from outside: std's panics on
            // Linux at a component of 256 bytes or more.
            const stat = airlock.stat(io, .cwd(), candidate, .{ .follow_symlinks = true }) catch |err| switch (err) {
                error.Canceled => {
                    gpa.free(candidate);
                    return error.Canceled;
                },
                else => null,
            };
            const usable = if (stat) |found| found.kind != .directory and (windows or (mayRun(io, candidate) catch |err| {
                gpa.free(candidate);
                return err;
            })) else false;
            if (usable) return candidate;
            gpa.free(candidate);
        }
    }
    return null;
}

fn mayRun(io: Io, path: []const u8) Io.Cancelable!bool {
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return true;
}

/// The variables that point a git at one particular repository. A program
/// relic starts for a repository it has open is started without them, from
/// the directory it is to work in, so a variable the caller's own process
/// inherited cannot send it to a different repository. The list is git's
/// own `local_repo_env`.
pub const repository_variables = [_][]const u8{
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_OBJECT_DIRECTORY",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_INDEX_FILE",
    "GIT_NO_REPLACE_OBJECTS",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_SHALLOW_FILE",
    "GIT_COMMON_DIR",
};

/// Whether git would hand this command line to a shell: it holds a byte of
/// `|&;<>()$\`\\"' \t\n*?[#~=%`.
pub fn needsShell(line: []const u8) bool {
    return std.mem.findAny(u8, line, "|&;<>()$`\\\"' \t\n*?[#~=%") != null;
}

const testing = std.testing;
const testgit = @import("../testing/git.zig");

test "a #! line names its interpreter by base name, as git for Windows reads it" {
    try testing.expectEqualStrings("sh", parseInterpreter("#!/bin/sh\necho\n").?);
    try testing.expectEqualStrings("env", parseInterpreter("#!/usr/bin/env python3\n").?);
    try testing.expectEqualStrings("bash", parseInterpreter("#!C:\\tools\\bash -e\r\n").?);
    try testing.expectEqualStrings("x\\bash", parseInterpreter("#!C:\\tools/x\\bash\n").?);
    try testing.expect(parseInterpreter("#!sh\n") == null);
    try testing.expect(parseInterpreter("echo\n") == null);
    try testing.expect(parseInterpreter("#!/bin/sh") == null);
}

fn testEnviron() !Environ.Map {
    var map = try testgit.programEnviron(testing.allocator);
    errdefer map.deinit();
    try map.put("RELIC_KEPT", "kept");
    try map.put("RELIC_GONE", "gone");
    return map;
}

/// A spawn hook that records it started and ended the child.
const SpawnHooks = struct {
    started: bool = false,
    /// The options carried the program, its argument and the variable set.
    prepared: bool = false,
    ended: bool = false,
    /// Why ending the child failed, which the test refuses.
    failure: ?Child.KillWaitError = null,
    interface: SpawnHook = .{ .vtable = &.{ .start = startChild, .terminate = endChild } },

    fn startChild(hook: *SpawnHook, gpa: Allocator, io: Io, options: Child.SpawnOptions) Child.SpawnError!Child {
        const self: *SpawnHooks = @fieldParentPtr("interface", hook);
        self.started = true;
        const hooked = options.environ.?.get("RELIC_HOOKED") orelse "";
        self.prepared = std.mem.eql(u8, suite.path(.process_fixture), options.argv[0]) and
            std.mem.eql(u8, "copy", options.argv[1]) and
            std.mem.eql(u8, "hooked", hooked);
        return Child.spawn(gpa, io, options);
    }

    fn endChild(hook: *SpawnHook, io: Io, child: *Child) void {
        const self: *SpawnHooks = @fieldParentPtr("interface", hook);
        self.ended = true;
        if (child.killWait(io, .zero)) |_| {} else |err| {
            self.failure = err;
        }
    }
};

test "Programs spawn hook receives prepared options and owns termination" {
    var env = try testEnviron();
    defer env.deinit();
    var hooks: SpawnHooks = .{};
    var outcome = try run(testing.allocator, testing.io, .{ .environ = &env, .spawn = &hooks.interface }, .{
        .argv = &.{ suite.path(.process_fixture), "copy" },
        .set = &.{.{ .name = "RELIC_HOOKED", .value = "hooked" }},
    }, .{
        .input = "hello",
    });
    defer outcome.deinit(testing.allocator);
    try testing.expectEqualStrings("hello", outcome.stdout);
    try testing.expect(hooks.started and hooks.ended);
    try expect.equal(null, hooks.failure);
    try testing.expect(hooks.prepared);
}

test "a command line reaches the shell as git hands it one, and its arguments stay arguments" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();
    const programs: Programs = .{ .environ = &environ };

    var outcome = try run(gpa, io, programs, .{
        .argv = &.{ "printf '%s|' \"$RELIC_SET\" \"$RELIC_KEPT\" \"$RELIC_GONE\"", "a b", "$HOME;x" },
        .shell = true,
        .set = &.{.{ .name = "RELIC_SET", .value = "set" }},
        .unset = &.{"RELIC_GONE"},
    }, .{});
    defer outcome.deinit(gpa);
    try testing.expect(outcome.succeeded());
    try testing.expectEqualStrings("set|kept||a b|$HOME;x|", outcome.stdout);
}

test "a program fed as its input is made writes as it reads, and one that stops reading is heard to its end" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    // Several times what the pipes and the buffers hold, so a side that
    // waited on the other would wait for ever.
    const line = "a line fed to a program\n";
    const lines = 100_000;
    for ([_]struct { command: []const u8, unread: bool, code: u8, said: []const u8 }{
        .{ .command = "cat; echo said >&2", .unread = false, .code = 0, .said = "said\n" },
        .{ .command = "echo gone >&2; exit 3", .unread = true, .code = 3, .said = "gone\n" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var said: Io.Writer.Allocating = .init(gpa);
        defer said.deinit();
        var fed: Fed = undefined;
        try fed.start(gpa, io, .{ .environ = &environ }, .{
            .invocation = .{ .argv = &.{case.command}, .shell = true, .stderr = .capture },
            .sinks = .{ .stdout = &out.writer, .stderr = &said.writer },
        });
        defer fed.deinit();
        const wrote = for (0..lines) |_| {
            fed.interface.writeAll(line) catch break false;
        } else if (fed.interface.splatByteAll('.', 3 * Fed.piece)) |_| true else |_| false;
        try expect.equal(!case.unread, wrote);
        const ended = try fed.finish();
        try expect.equal(case.unread, ended.unread);
        try expect.equal(Term{ .exited = case.code }, ended.term);
        try testing.expectEqualStrings(case.said, said.written());
        if (case.unread) continue;
        try expect.equal(@as(usize, line.len * lines + 3 * Fed.piece), out.written().len);
        for (0..lines) |i| try testing.expectEqualStrings(line, out.written()[i * line.len ..][0..line.len]);
        try testing.expect(std.mem.allEqual(u8, out.written()[line.len * lines ..], '.'));
    }
}

test "what Programs.unset names is gone from every program, before its own set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    try env.put("RELIC_PERLISH", "taken");
    try env.put("RELIC_KEPT", "kept");
    var outcome = try run(gpa, io, .{ .environ = &env, .unset = &.{"RELIC_PERLISH"} }, .{
        .argv = &.{"printf '%s|%s|%s' \"${RELIC_PERLISH-none}\" \"$RELIC_KEPT\" \"${RELIC_AGAIN-none}\""},
        .shell = true,
        .set = &.{.{ .name = "RELIC_AGAIN", .value = "set" }},
    }, .{});
    defer outcome.deinit(gpa);
    try std.testing.expectEqualStrings("none|kept|set", outcome.stdout);
}

test "a command line with nothing to interpret runs directly" {
    try testing.expect(!needsShell("git-credential-store"));
    try testing.expect(!needsShell("/usr/bin/ssh"));
    try testing.expect(needsShell("ssh -i key"));
    try testing.expect(needsShell("f() { cat; }; f"));
    const direct: CommandLine = try .init(testing.allocator, .{ .argv = &.{ "cat", "x" }, .shell = true });
    defer direct.deinit(testing.allocator);
    try expect.equal(@as(usize, 2), direct.argv.len);
    try testing.expectEqualStrings("cat", direct.argv[0]);
    const alone: CommandLine = try .init(testing.allocator, .{ .argv = &.{"cat | wc"}, .shell = true });
    defer alone.deinit(testing.allocator);
    try expect.equal(@as(usize, 4), alone.argv.len);
    try testing.expectEqualStrings("cat | wc", alone.argv[2]);
    try testing.expectEqualStrings("cat | wc", alone.argv[3]);
}

test "a script with no #! line is run by sh, found by its path or on PATH, as git runs one" {
    // Windows starts a script by the interpreter it names, and no other.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var work = testing.tmpDir(.{});
    defer work.cleanup();
    // Not to be taken for the one on `PATH`.
    for ([_]Io.Dir{ tmp.dir, work.dir }, [_][]const u8{ "printf '%s|' \"$@\"\ncat\nexit 3\n", "echo wrong\n" }) |dir, text| {
        try dir.writeFile(io, .{ .sub_path = "relic-plain", .data = text });
        const file = try dir.openFile(io, "relic-plain", .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const path = try gpa.print("{s}/relic-plain", .{dir_path});
    defer gpa.free(path);
    var environ = try testEnviron();
    defer environ.deinit();
    const search = try gpa.print("{s}:{s}", .{ dir_path, environ.get("PATH") orelse "/usr/bin:/bin" });
    defer gpa.free(search);
    try environ.put("PATH", search);
    for ([_][]const u8{ path, "relic-plain" }) |name| {
        for ([_]bool{ false, true }) |shell| {
            var outcome = try run(gpa, io, .{ .environ = &environ }, .{
                .argv = &.{ name, "a b", "$HOME" },
                .shell = shell,
                .cwd = .{ .dir = .of(work.dir) },
            }, .{ .input = "in" });
            defer outcome.deinit(gpa);
            try testing.expectEqualStrings("a b|$HOME|in", outcome.stdout);
            try expect.equal(Term{ .exited = 3 }, outcome.term);
        }
    }
}

test "input larger than a pipe goes in while output larger than a pipe comes out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();

    const input = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(input);
    for (input, 0..) |*b, i| b.* = @truncate(i *% 31);
    var outcome = try run(gpa, io, .{ .environ = &environ }, .{ .argv = &.{ suite.path(.process_fixture), "copy" } }, .{
        .input = input,
    });
    defer outcome.deinit(gpa);
    try testing.expect(outcome.succeeded());
    try expect.equalSlices(u8, input, outcome.stdout);
}

test "a failing program is its status, its diagnostics kept apart" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();

    var outcome = try run(gpa, io, .{ .environ = &environ }, .{
        .argv = &.{ suite.path(.process_fixture), "streams", "3" },
    }, .{
        .input = "ignored input",
    });
    defer outcome.deinit(gpa);
    try testing.expect(!outcome.succeeded());
    try expect.equal(Term{ .exited = 3 }, outcome.term);
    try testing.expectEqualStrings("out\n", outcome.stdout);
    try testing.expectEqualStrings("err\n", outcome.stderr);
}

test "output sent elsewhere is not collected, and the status still is" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();

    var outcome = try run(gpa, io, .{ .environ = &environ }, .{
        .argv = &.{ suite.path(.process_fixture), "streams", "4" },
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{});
    defer outcome.deinit(gpa);
    try expect.equal(Term{ .exited = 4 }, outcome.term);
    try testing.expectEqualStrings("", outcome.stdout);
    try testing.expectEqualStrings("", outcome.stderr);

    var kept = try run(gpa, io, .{ .environ = &environ }, .{
        .argv = &.{ suite.path(.process_fixture), "stderr" },
        .stdout = .ignore,
    }, .{});
    defer kept.deinit(gpa);
    try testing.expect(kept.succeeded());
    try testing.expectEqualStrings("err\n", kept.stderr);
}

test "output past the limit is refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();
    try expect.failure(error.OutputTooLong, run(gpa, io, .{ .environ = &environ }, .{
        .argv = &.{ suite.path(.process_fixture), "bytes" },
    }, .{ .output = .limited(1000) }));
}

test "timeout bounds a helper that closes its output and keeps running" {
    var env = try testEnviron();
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const input = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(input);
    @memset(input, 'i');
    // Exercise both EOF followed by a wait, and a writer blocked on a child
    // that never reads. Ignored output also proves no reader is needed for
    // the deadline to apply.
    for ([_][]const u8{ "", input }) |bytes| {
        for ([_]bool{ false, true }) |capture| {
            const result = run(testing.allocator, testing.io, .{ .environ = &env }, .{
                .argv = &.{ suite.path(.process_fixture), "closed-output" },
                .stdout = if (capture) .capture else .ignore,
                .stderr = if (capture) .capture else .ignore,
                .cwd = .{ .dir = .of(tmp.dir) },
            }, .{ .input = bytes, .timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } } });
            defer if (result) |value| {
                var outcome = value;
                outcome.deinit(testing.allocator);
            } else |_| {};
            try expect.failure(error.Timeout, if (result) |_| @as(Error!void, {}) else |err| @as(Error!void, err));
        }
    }
}

test "opposite full pipes refuse unavailable concurrency instead of deadlocking" {
    var env = try testEnviron();
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: Io.Threaded = .init(testing.allocator, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
    });
    defer threaded.deinit();
    const input = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(input);
    @memset(input, 'i');
    for ([_]RunOptions{
        .{ .timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } } },
        .{},
    }) |limits| {
        const result = run(testing.allocator, threaded.io(), .{ .environ = &env }, .{
            .argv = &.{ suite.path(.process_fixture), "opposite-pipes" },
            .cwd = .{ .dir = .of(tmp.dir) },
        }, blk: {
            var run_with: RunOptions = limits;
            run_with.input = input;
            break :blk run_with;
        });
        defer if (result) |value| {
            var outcome = value;
            outcome.deinit(testing.allocator);
        } else |_| {};
        try expect.failure(error.ConcurrencyUnavailable, if (result) |_| @as(Error!void, {}) else |err| @as(Error!void, err));
    }

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var outcome = try run(arena.allocator(), testing.io, .{ .environ = &env }, .{
        .argv = &.{ suite.path(.process_fixture), "opposite-pipes" },
        .cwd = .{ .dir = .of(tmp.dir) },
    }, .{
        .input = input,
    });
    defer outcome.deinit(arena.allocator());
    try testing.expect(outcome.succeeded());
    try expect.equal(input.len, outcome.stdout.len);
    for (outcome.stdout) |byte| try expect.equal(@as(u8, 'x'), byte);
}

// The input seam's own tests, reached from here as preflight's test imports ask.
test {
    _ = @import("input.zig");
}

test "a program relic starts has its three streams and no other descriptor of relic's, one without close-on-exec included" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var environ = try testEnviron();
    defer environ.deinit();
    // A connection, as relic's own to an LFS server is, at a number without
    // close-on-exec: `dup2` never copies the flag, so this is the state a
    // socket is in on Darwin between `socket` or `accept` and the `fcntl`
    // that marks it, where another thread's spawn can land. A child that
    // keeps it keeps the connection open after relic closes it, and the
    // server at the far end waits for the rest of a body that never comes.
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    //
    // The numbers are the lowest free ones from 200, `F_DUPFD`'s, never one the process
    // holds: `dup2` onto a number closes what is there, and a test process holds the
    // directories of the fixtures it keeps for every test after (testing/remote.zig's
    // histories). One kept at 200 was closed here, and each later copy of it copied an
    // empty directory: "not a git repository" (relic 775da7a0's full gate, three tests,
    // named by fd guards on the fixtures' directories). One taken first, marked, is the
    // test's own bystander: still marked after, it was never closed or replaced.
    const bystander = std.c.fcntl(stream.socket.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 200));
    if (bystander < 0) return error.SkipZigTest;
    defer _ = std.c.close(bystander);
    // `F_DUPFD` never copies close-on-exec.
    const unmarked = std.c.fcntl(stream.socket.handle, std.c.F.DUPFD, @as(c_int, 200));
    if (unmarked < 0) return error.SkipZigTest;
    defer _ = std.c.close(unmarked);
    try testing.expect(std.c.fcntl(unmarked, std.c.F.GETFD) & std.c.FD_CLOEXEC == 0);
    const command = try gpa.print("if test -e /dev/fd/{d}; then echo held; else echo free; fi", .{unmarked});
    defer gpa.free(command);
    var outcome = try run(gpa, io, .{ .environ = &environ }, .{
        .argv = &.{command},
        .shell = true,
    }, .{});
    defer outcome.deinit(gpa);
    try testing.expect(outcome.succeeded());
    try testing.expectEqualStrings("free\n", outcome.stdout);
    try testing.expect(std.c.fcntl(bystander, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
}
