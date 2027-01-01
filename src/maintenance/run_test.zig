//! `maintenance run` held to git 2.55's: the same repository maintained by
//! each, the tasks each ran compared (git's by its trace2 `maintenance`
//! regions) and what each then holds, as `repack`'s and `gc`'s tests read
//! it.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const testgit = @import("../testing/git.zig");
const shared = @import("repack_test.zig");
const collect_test = @import("collect_test.zig");
const run_mod = @import("run.zig");
const repo_mod = @import("../repo/repo.zig");
const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const order = @import("../text.zig").order;
const io = std.testing.io;
const gpa = std.testing.allocator;
const day = shared.day;

const Case = struct {
    args: []const []const u8,
    options: run_mod.RunOptions,
    config: []const [2][]const u8 = &.{},
    /// Loose blobs made in `objects/17`, the directory git estimates the
    /// loose objects by.
    loose_in_17: usize = 0,
    /// Conflicts in `rr-cache` named `17...`, each recorded that many days
    /// ago and never resolved.
    rerere_ages: []const i64 = &.{},
};

/// The tasks git ran, by the trace2 regions `maybe_run_task` enters, in
/// its order, each once.
fn gitTasks(trace: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"event\":\"region_enter\"") == null) continue;
        // `maintenance foreground` for the foreground phase, which comes
        // first.
        if (std.mem.find(u8, line, "\"category\":\"maintenance") == null) continue;
        const key = "\"label\":\"";
        const at = (std.mem.find(u8, line, key) orelse continue) + key.len;
        const end = std.mem.findScalarPos(u8, line, at, '"') orelse continue;
        const label = line[at..end];
        if (std.mem.eql(u8, label, "detach")) continue;
        var already = std.mem.splitScalar(u8, out.items, '\n');
        const seen = while (already.next()) |l| {
            if (std.mem.eql(u8, l, label)) break true;
        } else false;
        if (!seen) try out.print(gpa, "{s}\n", .{label});
    }
    return out.toOwnedSlice(gpa);
}

fn ourTasks(report: *const run_mod.RunReport) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // The foreground tasks first, as they run.
    for ([_]bool{ true, false }) |foreground| for (report.selection.slice()) |task| {
        const has_foreground = task == .gc or task == .pack_refs or task == .reflog_expire;
        if (has_foreground != foreground or report.outcomes.get(task) != .ran) continue;
        try out.print(gpa, "{s}\n", .{task.name()});
    };
    return out.toOwnedSlice(gpa);
}

/// `count` loose blobs whose names start `17`, found by trying contents
/// in turn: the same ones in every repository.
fn looseIn17(r: *testgit.Repo, count: usize, now: i64) !void {
    var made: usize = 0;
    var i: usize = 0;
    while (made < count) : (i += 1) {
        var content_buf: [32]u8 = undefined;
        const content = try std.mem.print(&content_buf, "loose {d}\n", .{i});
        var header_buf: [32]u8 = undefined;
        const header = try std.mem.print(&header_buf, "blob {d}\x00", .{content.len});
        var sha: std.crypto.hash.Sha1 = .init(.{});
        sha.update(header);
        sha.update(content);
        const digest = sha.finalResult();
        if (digest[0] != 0x17) continue;
        gpa.free(try r.runInput(io, &.{ "hash-object", "-w", "--stdin" }, content));
        // a day old in each copy, as `state` compares times
        const hex = std.fmt.bytesToHex(digest, .lower);
        var path_buf: [64]u8 = undefined;
        const path = try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
        try fs.setTimestamps(io, r.dir, path, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, now - day) * std.time.ns_per_s) } });
        made += 1;
    }
}

/// A conflict in `rr-cache` for each of `ages`, its preimage that many
/// days old and no postimage, under a name starting `17`.
fn recordConflicts(r: *testgit.Repo, ages: []const i64, now: i64) !void {
    for (ages, 0..) |age, n| {
        var path_buf: [96]u8 = undefined;
        const dir = try std.mem.print(&path_buf, ".git/rr-cache/17{x:0>38}", .{n});
        try r.dir.createDirPath(io, dir);
        var file_buf: [128]u8 = undefined;
        const file = try std.mem.print(&file_buf, "{s}/preimage", .{dir});
        try r.dir.writeFile(io, .{ .sub_path = file, .data = "<<<<<<<\na\n=======\nb\n>>>>>>>\n" });
        try fs.setTimestamps(io, r.dir, file, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, now - age * day) * std.time.ns_per_s) } });
    }
}

fn compare(format: testgit.RefFormat, cases: []const Case) !void {
    const now = Io.Clock.real.now(io).toSeconds();
    // Built once, and each side of each case a copy.
    var built = try shared.fixture(format, now);
    defer built.deinit();
    for (cases, 0..) |case, n| {
        var theirs = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer ours.deinit();
        // The settings, as `git config` writes them, by relic's writer:
        // what each maintenance reads, written for no process start.
        var expire: [32]u8 = undefined;
        var edits: std.ArrayList(repo_mod.Repository.ConfigEdit) = .empty;
        defer edits.deinit(gpa);
        try edits.appendSlice(gpa, &.{
            .{ .set = .{ .name = "gc.pruneExpire", .value = try std.mem.print(&expire, "@{d}", .{now - 14 * day}) } },
            .{ .set = .{ .name = "gc.autoDetach", .value = "false" } },
        });
        for (case.config) |kv| try edits.append(gpa, .{ .set = .{ .name = kv[0], .value = kv[1] } });
        for ([_]*testgit.Repo{ &theirs, &ours }) |r| {
            try r.configure(io, edits.items);
            try looseIn17(r, case.loose_in_17, now);
            try recordConflicts(r, case.rerere_ages, now);
        }
        var trace_name: [64]u8 = undefined;
        const trace_path = try std.mem.print(&trace_name, "trace-{d}.json", .{n});
        var trace_abs_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const trace_abs = trace_abs_buf[0..try theirs.tmp.dir.realPath(io, &trace_abs_buf)];
        const trace_file = try std.Io.Dir.path.join(gpa, &.{ trace_abs, trace_path });
        defer gpa.free(trace_file);
        try theirs.isolated.?.put("GIT_TRACE2_EVENT", trace_file);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "maintenance", "run", "--quiet" });
        try args.appendSlice(gpa, case.args);
        theirs.defaults = &collect_test.gc_settings;
        try theirs.exec(io, args.items);
        theirs.defaults = &testgit.default_settings;
        _ = theirs.isolated.?.swapRemove("GIT_TRACE2_EVENT");

        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var options = case.options;
        options.clock = .{ .now = Io.Clock.real.now(io) };
        options.programs = .{ .environ = &ours.isolated.? };
        var pack_options = options.pack orelse native.objectDatabase().packOptions();
        pack_options.threads = 1;
        options.pack = pack_options;
        const report = try run_mod.run(gpa, io, &native, options);
        try std.testing.expect(report.succeeded());

        const trace = try theirs.tmp.dir.readFileAlloc(io, trace_path, gpa, .limited(1 << 24));
        defer gpa.free(trace);
        const expected_tasks = try gitTasks(trace);
        defer gpa.free(expected_tasks);
        const actual_tasks = try ourTasks(&report);
        defer gpa.free(actual_tasks);
        std.testing.expectEqualStrings(expected_tasks, actual_tasks) catch |err| {
            std.debug.print("maintenance case {d}: the tasks run\n", .{n});
            return err;
        };
        inline for (.{ shared.state, collect_test.housekeeping }) |describe| {
            const expected = try describe(&theirs);
            defer gpa.free(expected);
            const actual = try describe(&ours);
            defer gpa.free(actual);
            std.testing.expectEqualStrings(expected, actual) catch |err| {
                std.debug.print("maintenance case {d}\n", .{n});
                return err;
            };
        }
        try ours.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
    }
}

// Each run is several processes of git's and a comparison of what each left, slow to
// start on macOS and Windows, so a test holds a few.
fn strategiesInFormat(format: testgit.RefFormat) !void {
    const c: @import("../text.zig").date.Context = .{ .now = Io.Clock.real.now(io) };
    try compare(format, &.{
        // The geometric strategy, git 2.55's default for a manual run.
        .{ .args = &.{}, .options = .{ .clock = c, .hooks = null, .programs = null } },
        .{ .args = &.{}, .options = .{ .clock = c, .hooks = null, .programs = null }, .config = &.{.{ "maintenance.strategy", "gc" }} },
        .{ .args = &.{}, .options = .{ .clock = c, .hooks = null, .programs = null }, .config = &.{.{ "maintenance.strategy", "incremental" }} },
        .{ .args = &.{}, .options = .{ .clock = c, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.commit-graph.enabled", "false" }, .{ "maintenance.loose-objects.enabled", "true" } } },
    });
}

test "maintenance run runs the tasks git's does and leaves what git's leaves, in both ref formats: each strategy, and tasks enabled and disabled" {
    try testgit.eachRefFormat(strategiesInFormat);
}

fn tasksInFormat(format: testgit.RefFormat) !void {
    const c: @import("../text.zig").date.Context = .{ .now = Io.Clock.real.now(io) };
    try compare(format, &.{
        .{ .args = &.{"--task=loose-objects"}, .options = .{ .clock = c, .tasks = &.{.loose_objects}, .hooks = null, .programs = null } },
        .{ .args = &.{"--task=incremental-repack"}, .options = .{ .clock = c, .tasks = &.{.incremental_repack}, .hooks = null, .programs = null } },
        .{ .args = &.{ "--task=pack-refs", "--task=gc" }, .options = .{ .clock = c, .tasks = &.{ .pack_refs, .gc }, .hooks = null, .programs = null } },
        .{ .args = &.{"--task=geometric-repack"}, .options = .{ .clock = c, .tasks = &.{.geometric_repack}, .hooks = null, .programs = null }, .config = &.{.{ "maintenance.geometric-repack.splitFactor", "3" }} },
    });
}

test "maintenance run runs the tasks git's does and leaves what git's leaves, in both ref formats: the tasks named" {
    try testgit.eachRefFormat(tasksInFormat);
}

fn schedulesInFormat(format: testgit.RefFormat) !void {
    const c: @import("../text.zig").date.Context = .{ .now = Io.Clock.real.now(io) };
    try compare(format, &.{
        .{ .args = &.{"--schedule=daily"}, .options = .{ .clock = c, .schedule = .daily, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.strategy", "incremental" }, .{ "maintenance.prefetch.enabled", "false" } } },
        .{ .args = &.{"--schedule=weekly"}, .options = .{ .clock = c, .schedule = .weekly, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.strategy", "incremental" }, .{ "maintenance.prefetch.enabled", "false" } } },
        .{ .args = &.{"--schedule=hourly"}, .options = .{ .clock = c, .schedule = .hourly, .hooks = null, .programs = null } },
    });
}

test "maintenance run runs the tasks git's does and leaves what git's leaves, in both ref formats: each schedule" {
    try testgit.eachRefFormat(schedulesInFormat);
}

fn autoInFormat(format: testgit.RefFormat) !void {
    const c: @import("../text.zig").date.Context = .{ .now = Io.Clock.real.now(io) };
    try compare(format, &.{
        .{ .args = &.{"--auto"}, .options = .{ .clock = c, .auto = true, .hooks = null, .programs = null } },
        .{ .args = &.{"--auto"}, .options = .{ .clock = c, .auto = true, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.geometric-repack.auto", "-1" }, .{ "maintenance.commit-graph.auto", "1" }, .{ "maintenance.reflog-expire.auto", "1" } } },
        .{ .args = &.{"--auto"}, .options = .{ .clock = c, .auto = true, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.strategy", "gc" }, .{ "gc.autoPackLimit", "1" } } },
        .{ .args = &.{ "--auto", "--task=loose-objects", "--task=incremental-repack" }, .options = .{ .clock = c, .auto = true, .tasks = &.{ .loose_objects, .incremental_repack }, .hooks = null, .programs = null }, .config = &.{ .{ "maintenance.loose-objects.auto", "5" }, .{ "maintenance.incremental-repack.auto", "2" } } },
        .{ .args = &.{ "--auto", "--task=worktree-prune", "--task=rerere-gc" }, .options = .{ .clock = c, .auto = true, .tasks = &.{ .worktree_prune, .rerere_gc }, .hooks = null, .programs = null } },
    });
}

test "maintenance run --auto runs the tasks whose conditions git's would, in both ref formats" {
    try testgit.eachRefFormat(autoInFormat);
}

fn thresholdsInFormat(format: testgit.RefFormat) !void {
    const c: @import("../text.zig").date.Context = .{ .now = Io.Clock.real.now(io) };
    // Loose objects past git 2.55's threshold for the geometric task and
    // short of git 2.56's, `gc --auto`'s; then past the one set.
    try compare(format, &.{
        .{ .args = &.{ "--auto", "--task=geometric-repack" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.geometric_repack}, .hooks = null, .programs = null }, .loose_in_17 = 3 },
        .{ .args = &.{ "--auto", "--task=geometric-repack" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.geometric_repack}, .hooks = null, .programs = null }, .loose_in_17 = 3, .config = &.{.{ "maintenance.geometric-repack.auto", "300" }} },
        // rerere-gc: fresh records only, too few stale ones for the 512
        // git 2.56 asks (each counting 256), enough, and past a limit set
        .{ .args = &.{ "--auto", "--task=rerere-gc" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.rerere_gc}, .hooks = null, .programs = null }, .rerere_ages = &.{ 1, 2, 3 } },
        .{ .args = &.{ "--auto", "--task=rerere-gc" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.rerere_gc}, .hooks = null, .programs = null }, .rerere_ages = &.{ 1, 30 } },
        .{ .args = &.{ "--auto", "--task=rerere-gc" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.rerere_gc}, .hooks = null, .programs = null }, .rerere_ages = &.{ 30, 40 } },
        .{ .args = &.{ "--auto", "--task=rerere-gc" }, .options = .{ .clock = c, .auto = true, .tasks = &.{.rerere_gc}, .hooks = null, .programs = null }, .rerere_ages = &.{30}, .config = &.{.{ "maintenance.rerere-gc.auto", "256" }} },
    });
}

test "maintenance run --auto runs geometric-repack and rerere-gc past git 2.56's thresholds and the ones set, in both ref formats" {
    try testgit.eachRefFormat(thresholdsInFormat);
}

test "the tasks a run takes, as git's initialize_task_config chooses them" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var native = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer native.deinit(io);
    const Expect = struct { config: ?[2][]const u8, schedule: ?run_mod.Schedule, tasks: []const run_mod.Task };
    const cases = [_]Expect{
        .{ .config = null, .schedule = null, .tasks = &.{ .geometric_repack, .commit_graph, .pack_refs, .reflog_expire, .worktree_prune, .rerere_gc } },
        .{ .config = null, .schedule = .daily, .tasks = &.{} },
        .{ .config = .{ "maintenance.strategy", "incremental" }, .schedule = null, .tasks = &.{.gc} },
        .{ .config = .{ "maintenance.strategy", "Incremental" }, .schedule = .hourly, .tasks = &.{ .prefetch, .commit_graph } },
        .{ .config = .{ "maintenance.strategy", "incremental" }, .schedule = .weekly, .tasks = &.{ .prefetch, .loose_objects, .incremental_repack, .commit_graph, .pack_refs } },
        .{ .config = .{ "maintenance.strategy", "geometric" }, .schedule = .daily, .tasks = &.{ .geometric_repack, .commit_graph, .pack_refs } },
    };
    for (cases) |case| {
        var unset = try git.capture(io, &.{ "config", "--unset-all", "maintenance.strategy" });
        defer unset.deinit(gpa);
        // 5: there was none.
        try unset.expectEnd(&.{ 0, 5 });
        if (case.config) |kv| try git.setConfig(io, kv[0], kv[1]);
        _ = try native.refreshConfig(io, .{});
        const selection = try run_mod.selectTasks(&native, &.{}, case.schedule);
        try expect.equalSlices(run_mod.Task, case.tasks, selection.slice());
    }
    try git.setConfig(io, "maintenance.strategy", "nightly");
    _ = try native.refreshConfig(io, .{});
    try expect.failure(error.UnknownMaintenanceStrategy, run_mod.selectTasks(&native, &.{}, null));
    try expect.failure(error.TaskSelectedTwice, run_mod.selectTasks(&native, &.{ .gc, .gc }, null));
    try expect.failure(error.IncompatibleOptions, run_mod.selectTasks(&native, &.{.gc}, .daily));
    try expect.equal(run_mod.Task.loose_objects, run_mod.Task.parse("Loose-Objects").?);
}

const schedule = @import("schedule.zig");
const testnet = @import("../testing/net.zig");

/// The files git's `maintenance start` writes for `scheduler`, its
/// scheduler a no-op as git's tests have it, compared with relic's.
fn startWrites(scheduler: schedule.Scheduler, flag: []const u8, mock: []const u8) !void {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try shared.commitAt(&git, testgit.fixture_date, "one");
    var home_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    try git.tmp.dir.createDirPath(io, "home");
    const home_dir = try git.tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    const home = home_buf[0..try home_dir.realPath(io, &home_buf)];
    const xdg = try std.Io.Dir.path.join(gpa, &.{ home, ".config" });
    defer gpa.free(xdg);
    try git.isolated.?.put("HOME", home);
    try git.isolated.?.put("XDG_CONFIG_HOME", xdg);
    try git.isolated.?.put("GIT_TEST_MAINT_SCHEDULER", mock);
    try git.exec(io, &.{ "maintenance", "start", flag });
    const exec_path = try git.line(io, &.{"--exec-path"});
    defer gpa.free(exec_path);
    var reg = try schedule.registration(gpa, scheduler, .{ .exec_path = exec_path, .minute = 13 });
    defer reg.deinit();
    const base = switch (reg.base) {
        .home => "home",
        .xdg_config_home => "home/.config",
        .none => unreachable,
    };
    for (reg.entries) |entry| {
        const path = try std.Io.Dir.path.join(gpa, &.{ base, entry.path });
        defer gpa.free(path);
        const written = try git.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(written);
        std.testing.expectEqualStrings(written, entry.contents) catch |err| {
            std.debug.print("{t}: {s}\n", .{ scheduler, entry.path });
            return err;
        };
    }
}

test "maintenance start's launchd plists and systemd units are git's, byte for byte" {
    try startWrites(.launchctl, "--scheduler=launchctl", "launchctl:true");
    try startWrites(.systemd_timer, "--scheduler=systemd-timer", "systemctl:true");
}

test "the crontab region and the schtasks tasks are git's" {
    const inputs: schedule.Inputs = .{ .exec_path = "/usr/libexec/git-core", .minute = 7 };
    const existing = "0 * * * * other job\n# BEGIN GIT MAINTENANCE SCHEDULE\nold line\n# END GIT MAINTENANCE SCHEDULE\nlast job";
    const added = try schedule.crontab(gpa, existing, inputs);
    defer gpa.free(added);
    try std.testing.expectEqualStrings(
        \\0 * * * * other job
        \\last job
        \\# BEGIN GIT MAINTENANCE SCHEDULE
        \\# The following schedule was created by Git
        \\# Any edits made in this region might be
        \\# replaced in the future by a Git command.
        \\
        \\7 1-23 * * * "/usr/libexec/git-core/git" --exec-path="/usr/libexec/git-core" -c credential.interactive=false -c core.askPass=true  for-each-repo --keep-going --config=maintenance.repo maintenance run --schedule=hourly
        \\7 0 * * 1-6 "/usr/libexec/git-core/git" --exec-path="/usr/libexec/git-core" -c credential.interactive=false -c core.askPass=true  for-each-repo --keep-going --config=maintenance.repo maintenance run --schedule=daily
        \\7 0 * * 0 "/usr/libexec/git-core/git" --exec-path="/usr/libexec/git-core" -c credential.interactive=false -c core.askPass=true  for-each-repo --keep-going --config=maintenance.repo maintenance run --schedule=weekly
        \\
        \\# END GIT MAINTENANCE SCHEDULE
        \\
    , added);
    const removed = try schedule.crontab(gpa, added, null);
    defer gpa.free(removed);
    try std.testing.expectEqualStrings("0 * * * * other job\nlast job\n", removed);

    var reg = try schedule.registration(gpa, .schtasks, .{ .exec_path = "C:/Program Files/Git/mingw64/libexec/git-core", .minute = 7 });
    defer reg.deinit();
    try std.testing.expectEqualStrings("Git Maintenance (weekly)", reg.entries[2].path);
    try std.testing.expect(std.mem.find(u8, reg.entries[2].contents, "<StartBoundary>2020-01-01T00:07:00</StartBoundary>\n<Enabled>true</Enabled>\n<ScheduleByWeek>\n<DaysOfWeek>\n<Sunday />") != null);
    try std.testing.expect(std.mem.find(u8, reg.entries[0].contents, "<Command>\"C:/Program Files/Git/mingw64/libexec/git-core\\headless-git.exe\"</Command>\n<Arguments>--exec-path=\"C:/Program Files/Git/mingw64/libexec/git-core\" -c credential.interactive=false -c core.askPass=true  for-each-repo --keep-going --config=maintenance.repo maintenance run --schedule=hourly</Arguments>") != null);
    try expect.failure(error.NotFiles, schedule.registration(gpa, .cron, .{ .exec_path = "", .minute = 0 }));
    try expect.equal(schedule.Scheduler.systemd_timer, schedule.Scheduler.parse("Systemd").?);
}

test "maintenance register and unregister write what git's write" {
    var theirs = try testgit.Repo.init(gpa, io, &.{});
    defer theirs.deinit();
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try theirs.writeFile(io, "global", "[user]\n\tname = x\n");
    try ours.writeFile(io, "global", "[user]\n\tname = x\n");
    var their_global_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    // git names a repository with forward slashes on Windows too, as
    // register does.
    const their_global = try fs.realPath(io, theirs.dir, &their_global_buf);
    const global_path = try std.Io.Dir.path.join(gpa, &.{ their_global, "global" });
    defer gpa.free(global_path);
    try theirs.exec(io, &.{ "maintenance", "register", "--config-file", global_path });
    try theirs.exec(io, &.{ "maintenance", "register", "--config-file", global_path });
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    try run_mod.register(gpa, io, &native, .{ .dir = .of(ours.dir), .sub_path = "global" });
    // A file outside the configuration is not read for the check, so git
    // lists the repository again.
    try run_mod.register(gpa, io, &native, .{ .dir = .of(ours.dir), .sub_path = "global" });
    for ([_][]const u8{ "maintenance.auto", "maintenance.strategy" }) |key| {
        const expected = try theirs.line(io, &.{ "config", "--local", key });
        defer gpa.free(expected);
        const actual = try ours.line(io, &.{ "config", "--local", key });
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    // Each file lists its own repository once, in the same place.
    var our_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const our_path = try fs.realPath(io, ours.dir, &our_buf);
    const theirs_file = try theirs.readFile(io, "global");
    defer gpa.free(theirs_file);
    const ours_file = try ours.readFile(io, "global");
    defer gpa.free(ours_file);
    const expected = try std.mem.replaceOwned(u8, gpa, theirs_file, their_global, our_path);
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, ours_file);

    try theirs.exec(io, &.{ "maintenance", "unregister", "--config-file", global_path });
    try run_mod.unregister(gpa, io, &native, .{ .dir = .of(ours.dir), .sub_path = "global" });
    const theirs_after = try theirs.readFile(io, "global");
    defer gpa.free(theirs_after);
    const ours_after = try ours.readFile(io, "global");
    defer gpa.free(ours_after);
    try std.testing.expectEqualStrings(theirs_after, ours_after);
    try expect.failure(error.NotRegistered, run_mod.unregister(gpa, io, &native, .{ .dir = .of(ours.dir), .sub_path = "global" }));
    try run_mod.unregister(gpa, io, &native, .{ .dir = .of(ours.dir), .sub_path = "global", .force = true });
}

test "the prefetch task fetches each remote into refs/prefetch/ as git's" {
    const fetch = @import("../transport/fetch.zig");
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try shared.commitAt(&source, testgit.fixture_date, "one");
    try source.exec(io, &.{ "tag", "v1" });
    var source_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const source_path = source_buf[0..try source.dir.realPath(io, &source_buf)];
    var repos: [2]testgit.Repo = undefined;
    for (&repos) |*r| {
        r.* = try testgit.Repo.init(gpa, io, &.{});
        try r.addRemote(io, "origin", source_path);
        try r.addRemote(io, "skipped", source_path);
        try r.setConfig(io, "remote.skipped.skipDefaultUpdate", "true");
        try r.exec(io, &.{ "fetch", "-q", "origin" });
    }
    defer for (&repos) |*r| r.deinit();
    try shared.commitAt(&source, testgit.fixture_date + 60, "two");
    try source.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try shared.commitAt(&source, testgit.fixture_date + 120, "three");
    try source.exec(io, &.{ "tag", "v2" });
    try repos[0].exec(io, &.{ "maintenance", "run", "--quiet", "--task=prefetch" });

    var native = try repo_mod.Repository.open(gpa, io, repos[1].dir, .{});
    defer native.deinit(io);
    var prefetcher: fetch.Prefetcher = .{ .gpa = gpa, .options = .{ .hooks = null, .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 }, .means = .{ .programs = .{ .environ = &repos[1].isolated.? }, .network = &testnet.network } } };
    const report = try run_mod.run(gpa, io, &native, .{ .clock = .{ .now = Io.Clock.real.now(io) }, .tasks = &.{.prefetch}, .prefetch = prefetcher.maintenance(), .hooks = null, .programs = null });
    try std.testing.expect(report.succeeded());
    const expected = try repos[0].run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer gpa.free(expected);
    const actual = try repos[1].run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(std.mem.find(u8, actual, "refs/prefetch/remotes/origin/side") != null);
    // `--no-write-fetch-head`: each `FETCH_HEAD` is the first fetch's.
    const their_head = try repos[0].readFile(io, ".git/FETCH_HEAD");
    defer gpa.free(their_head);
    const our_head = try repos[1].readFile(io, ".git/FETCH_HEAD");
    defer gpa.free(our_head);
    try std.testing.expectEqualStrings(their_head, our_head);
}

/// Each commit of the commit graph with its changed-path filter: none,
/// or its version and bytes in hex.
fn graphFilters(repo: *testgit.Repo) ![]u8 {
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var graph = (try native.objectDatabase().commitGraph(io)) orelse return out.toOwnedSlice(gpa);
    defer graph.deinit();
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    for (0..graph.count) |i| {
        var hex: [@import("../hash/hash.zig").max_hex_len]u8 = undefined;
        const name = (try graph.nameAt(@intCast(i))).hex(&hex);
        const filter = try graph.changedPaths(@intCast(i));
        try lines.append(gpa, if (filter) |f| (if (f.bytes.len == 0) try gpa.print("{s} none", .{name}) else try gpa.print("{s} v{d} {x}", .{ name, f.settings.version, f.bytes })) else try gpa.print("{s} none", .{name}));
    }
    order.bytes([]u8, lines.items);
    for (lines.items) |l| try out.print(gpa, "{s}\n", .{l});
    return out.toOwnedSlice(gpa);
}

test "the commit-graph task writes the changed-path filters git's does: changedPaths, maxNewFilters, changedPathsVersion, readChangedPaths" {
    const GraphCase = struct { config: []const [2][]const u8, seed_filters: bool = false };
    const cases = [_]GraphCase{
        .{ .config = &.{} },
        .{ .config = &.{.{ "commitGraph.changedPaths", "true" }} },
        .{ .config = &.{ .{ "commitGraph.changedPaths", "true" }, .{ "commitGraph.maxNewFilters", "2" } } },
        .{ .config = &.{ .{ "commitGraph.changedPaths", "true" }, .{ "commitGraph.changedPathsVersion", "2" } } },
        .{ .config = &.{.{ "commitGraph.readChangedPaths", "false" }}, .seed_filters = true },
        .{ .config = &.{.{ "commitGraph.maxNewFilters", "1" }}, .seed_filters = true },
    };
    for (cases, 0..) |case, n| {
        var repos: [2]testgit.Repo = undefined;
        for (&repos) |*r| {
            r.* = try testgit.Repo.init(gpa, io, &.{});
            for (0..3) |i| {
                var text: [32]u8 = undefined;
                try shared.commitAt(r, testgit.fixture_date + @as(i64, @intCast(i)) * 60, try std.mem.print(&text, "version {d}\n", .{i}));
            }
            // A graph with filters for the first three commits.
            if (case.seed_filters) try r.exec(io, &.{ "commit-graph", "write", "--reachable", "--changed-paths" });
            for (3..6) |i| {
                var text: [32]u8 = undefined;
                try shared.commitAt(r, testgit.fixture_date + @as(i64, @intCast(i)) * 60, try std.mem.print(&text, "version {d}\n", .{i}));
            }
            for (case.config) |kv| try r.configure(io, &.{.{ .set = .{ .name = kv[0], .value = kv[1] } }});
        }
        defer for (&repos) |*r| r.deinit();
        try repos[0].exec(io, &.{ "maintenance", "run", "--quiet", "--task=commit-graph" });
        var native = try repo_mod.Repository.open(gpa, io, repos[1].dir, .{});
        defer native.deinit(io);
        const report = try run_mod.run(gpa, io, &native, .{ .clock = .{ .now = Io.Clock.real.now(io) }, .tasks = &.{.commit_graph}, .hooks = null, .programs = null });
        try std.testing.expect(report.succeeded());
        const expected = try graphFilters(&repos[0]);
        defer gpa.free(expected);
        const actual = try graphFilters(&repos[1]);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("commit-graph case {d}\n", .{n});
            return err;
        };
    }
}

test "the commit-graph task's condition counts down to a shallow repository's boundary, as git's does" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "one", "two", "three" }, 0..) |message, i| try shared.commitAt(&repo, testgit.fixture_date + @as(i64, @intCast(i)) * 60, message);
    // Two commits, and nothing below them, as a clone of that depth leaves.
    const boundary = try repo.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(boundary);
    const below = try repo.line(io, &.{ "rev-parse", "HEAD~2" });
    defer gpa.free(below);
    const text = try gpa.print("{s}\n", .{boundary});
    defer gpa.free(text);
    try repo.writeFile(io, ".git/shallow", text);
    try repo.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
    try repo.exec(io, &.{ "prune", "--expire=now" });
    try repo.exec(io, &.{ "maintenance", "run", "--quiet", "--auto", "--task=commit-graph" });
    for ([_][]const u8{ "100", "3", "2" }, [_]bool{ false, false, true }) |limit, needed| {
        try repo.setConfig(io, "maintenance.commit-graph.auto", limit);
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try std.testing.expect(!try native.objectDatabase().exists(io, try hash.Oid.parse(.sha1, below)));
        const options: run_mod.RunOptions = .{ .clock = .{ .now = Io.Clock.real.now(io) }, .auto = true, .tasks = &.{.commit_graph}, .hooks = null, .programs = null };
        try expect.equal(needed, try run_mod.isNeeded(gpa, io, &native, options));
        const report = try run_mod.run(gpa, io, &native, options);
        try std.testing.expect(report.succeeded());
    }
}

test "a cancel that lands in a task, or in asking whether it is needed, stops the run and is returned, not recorded as the task failing" {
    const shakedown = @import("shakedown");
    const testing_io = @import("../testing/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var made = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    made.deinit(io);
    const Maintain = struct {
        dir: Io.Dir,
        now: Io.Timestamp,
        repo: repo_mod.Repository = undefined,
        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            m.repo = try repo_mod.Repository.open(gpa, io, m.dir, .{});
        }
        // Two tasks, each first asked whether it is needed, then run: a
        // cancel in either is the run's, and the next task does not run.
        pub fn run(m: *@This(), fio: Io) !void {
            for ([_]bool{ true, false }) |auto| {
                _ = try run_mod.run(gpa, fio, &m.repo, .{ .clock = .{ .now = m.now }, .auto = auto, .tasks = &.{ .worktree_prune, .rerere_gc }, .hooks = null, .programs = null });
            }
        }
        pub fn check(_: *@This(), fio: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(fio, result, injected);
        }
        pub fn tearDown(m: *@This()) void {
            m.repo.deinit(io);
        }
    };
    var maintain: Maintain = .{ .dir = tmp.dir, .now = Io.Clock.real.now(io) };
    try testing_io.everyCancel(gpa, io, &maintain);
}

test "a cancel that lands in the prefetch comes back through maintenance.Prefetch, not as a fetch that failed" {
    const fetch = @import("../transport/fetch.zig");
    const testing_io = @import("../testing/io.zig");
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try shared.commitAt(&source, testgit.fixture_date, "one");
    var source_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const source_path = source_buf[0..try source.dir.realPath(io, &source_buf)];
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try ours.addRemote(io, "origin", source_path);
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    const Prefetch = struct {
        repo: *repo_mod.Repository,
        prefetcher: fetch.Prefetcher,
        now: Io.Timestamp,
        pub fn run(p: *@This(), fio: Io) !void {
            _ = try run_mod.run(gpa, fio, p.repo, .{ .clock = .{ .now = p.now }, .tasks = &.{.prefetch}, .prefetch = p.prefetcher.maintenance(), .hooks = null, .programs = null });
        }
    };
    var prefetch: Prefetch = .{
        .repo = &native,
        .prefetcher = .{ .gpa = gpa, .options = .{ .hooks = null, .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 }, .means = .{ .programs = .{ .environ = &ours.isolated.? }, .network = &testnet.network } } },
        .now = Io.Clock.real.now(io),
    };
    try testing_io.eachCallCanceled(gpa, io, &prefetch, .dirOpenFile);
}
