const std = @import("std");
/// airlock's build, for its test seam and the aegis it is built on.
const airlock_build = @import("airlock");

/// The tests a test binary holds (`-Dsuite`).
const Suite = enum { whole, quick, arch };

/// The ref formats the tests' comparisons with git run in (`-Dref-formats`).
const RefFormats = enum { files, reftable, both };

/// What a project that depends on relic builds: the `relic` module, on aegis,
/// conduit, reactor, sweep, parallax, airlock, warp, hold, xenoglyph and ladar. The
/// modules over it are made when a build asks for them, each by a function
/// named for it: `lfs`, Git LFS, over strand; and `net`, the network relic
/// reaches remotes over, over uplink, cloak and almanac too. Those four are lazy
/// dependencies the functions ask for, so a program on `relic` alone fetches
/// none of them. relic has no build option: what a program reaches is chosen
/// where it calls relic, an operation that reaches a remote taking a
/// `transport.Means`, whose `network` is `&relic_net.network` or `null`. The
/// tests, examples, benchmarks and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    //=====================================================================
    // The module. aegis owns its secrets; conduit runs programs and carries
    // its platform linkage; command preparation and the permission to run
    // remain here. sweep matches git's globs, parallax diffs and merges
    // lines, warp compresses, hold writes tars, airlock makes writes durable and xenoglyph
    // composes the names macOS hands back decomposed.
    //=====================================================================

    // Said in the literal form, its root a path, as `lfs`'s and `net`'s are,
    // so what the package exports is read from this text (preflight's
    // changelog check).
    _ = b.addModule("relic", .{
        .root_source_file = b.path("src/relic.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(b, target, optimize, coreModule(b, target, optimize)),
    });
}

/// `relic_lfs`, Git LFS, of the relic instance `dep`: on that instance's
/// `relic`, whose repositories it takes, for its target and in its mode. Made
/// on the first ask and kept with the instance, so whatever asks one instance
/// gets one module. Null until strand is fetched, which reads the JSON its
/// servers and custom transfer agents send: return from `build`, and Zig
/// fetches it and runs the build again.
///
///     const relic = b.dependency("relic", .{ .target = target, .optimize = optimize });
///     const relic_lfs = @import("relic").lfs(relic) orelse return;
///     program.root_module.addImport("relic_lfs", relic_lfs);
///
/// Its `server`, a handler for uplink's server, needs `net` asked for too.
pub fn lfs(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("relic_lfs")) |made| return made;
    const relic = dep.module("relic");
    const target = relic.resolved_target.?; // safe: `build` gives the module both
    const optimize = relic.optimize.?;
    const strand = lazyModule(d, "strand", target, optimize) orelse return null;
    const module = d.addModule("relic_lfs", .{
        .root_source_file = d.path("src/lfs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(d, target, optimize, coreOf(relic)),
    });
    module.addImport("strand", strand);
    return module;
}

/// `relic_net`, the network relic reaches HTTP(S) and `git://` remotes over,
/// of the relic instance `dep`: made and kept as `lfs` is, with the
/// instance's `relic_lfs`, whose HTTP engine is its own too. Null until
/// uplink, which speaks HTTP and dials, cloak, which holds the certificates,
/// keys and trust TLS uses, almanac, which reads HTTP's dates, and strand are
/// fetched.
///
/// It gives the instance's core and `relic_lfs` uplink, cloak and almanac,
/// which their engines are written over. Nothing but relic_net names those engines
/// (`check-offline`), so a program without it compiles without them.
pub fn net(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("relic_net")) |made| return made;
    const relic = dep.module("relic");
    const target = relic.resolved_target.?; // safe: `build` gives the module both
    const optimize = relic.optimize.?;
    const core = coreOf(relic);
    // Each package asked for before any is looked at: one pass marks them all.
    const over_lfs = lfs(dep);
    const engines = netPackages(d, target, optimize);
    const lfs_module = over_lfs orelse return null;
    const packages = engines orelse return null;
    addImports(core.module, packages);
    addImports(lfs_module, packages);
    const module = d.addModule("relic_net", .{
        .root_source_file = d.path("src/net.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(d, target, optimize, core),
    });
    module.addImport("relic_lfs", lfs_module);
    return module;
}

/// relic's core, from `p`, relic's own build, for `target` and `optimize`:
/// every file but the public roots and LFS's, rooted at `src/core.zig`,
/// made with `createModule` so that no consumer can name it. It imports
/// aegis, conduit, reactor, sweep, parallax, airlock, warp, hold, xenoglyph and
/// ladar; uplink, cloak and almanac are `net`'s to give it.
fn coreModule(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) Core {
    return .{
        .module = p.createModule(.{
            .root_source_file = p.path("src/core.zig"),
            .target = target,
            .optimize = optimize,
            .imports = moduleImports(p, target, optimize),
        }),
        .readme = p.createModule(.{ .root_source_file = p.path("README.md") }),
    };
}

/// The core, and the modules the roots over it share with it: a file
/// belongs to one module in a compilation, and what `relic_lfs` and
/// `relic_net` hand out is `relic`'s own type.
const Core = struct {
    module: *std.Build.Module,
    /// `README.md`, whose module tables the public roots check.
    readme: *std.Build.Module,
};

/// The core beneath `relic`, a `relic` module `build` made.
fn coreOf(relic: *std.Build.Module) Core {
    return .{ .module = relic.import_table.get("relic_core").?, .readme = relic.import_table.get("README.md").? }; // safe: `rootImports` gave it both
}

/// The `relic` module over `core`, as `build` adds it, for the benchmarks
/// and the network proof: `src/relic.zig`, which reaches every namespace
/// through the core and checks the README's module table against the API
/// as it compiles.
fn relicModule(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: Core) *std.Build.Module {
    return p.createModule(.{
        .root_source_file = p.path("src/relic.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(p, target, optimize, core),
    });
}

/// The `relic_lfs` module over `core` and strand, as `lfs` makes it, for
/// the benchmarks and the network proof: rooted at `src/lfs.zig`.
fn lfsModule(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: Core) *std.Build.Module {
    const module = p.createModule(.{
        .root_source_file = p.path("src/lfs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(p, target, optimize, core),
    });
    if (lazyModule(p, "strand", target, optimize)) |strand| module.addImport("strand", strand);
    return module;
}

/// The `relic_net` module over `core` and `lfs_module`, as `net` makes it,
/// for its contract and the benchmarks: rooted at `src/net.zig`, both given
/// uplink, cloak and almanac.
fn netModule(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: Core, lfs_module: *std.Build.Module) *std.Build.Module {
    for ([_]*std.Build.Module{ core.module, lfs_module }) |module| addImports(module, netPackages(p, target, optimize) orelse &.{});
    const module = p.createModule(.{
        .root_source_file = p.path("src/net.zig"),
        .target = target,
        .optimize = optimize,
        .imports = rootImports(p, target, optimize, core),
    });
    module.addImport("relic_lfs", lfs_module);
    return module;
}

/// What a public root imports: the core's own imports, the core itself as
/// `relic_core`, and `README.md`, whose module table it checks against its
/// API as it compiles.
fn rootImports(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: Core) []const std.Build.Module.Import {
    return std.mem.concat(p.allocator, std.Build.Module.Import, &.{ moduleImports(p, target, optimize), &.{
        .{ .name = "relic_core", .module = core.module },
        .{ .name = "README.md", .module = core.readme },
    } }) catch @panic("out of memory");
}

/// What the core imports, from `p`, relic's own build, for `target` and
/// `optimize`: the packages every project that depends on relic fetches. A
/// public root takes the same.
fn moduleImports(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const names = [_][]const u8{ "aegis", "conduit", "reactor", "sweep", "parallax", "airlock", "warp", "hold", "xenoglyph", "ladar" };
    const imports = p.allocator.alloc(std.Build.Module.Import, names.len) catch @panic("out of memory");
    for (imports, names) |*import, name| import.* = .{ .name = name, .module = p.dependency(name, .{ .target = target, .optimize = optimize }).module(name) };
    return imports;
}

/// uplink, cloak and almanac, what relic_net's engines are written over, or
/// null until the build has fetched all three.
fn netPackages(p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) ?[]const std.Build.Module.Import {
    const uplink = lazyModule(p, "uplink", target, optimize);
    const cloak = lazyModule(p, "cloak", target, optimize);
    const almanac = lazyModule(p, "almanac", target, optimize);
    return p.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "uplink", .module = uplink orelse return null },
        .{ .name = "cloak", .module = cloak orelse return null },
        .{ .name = "almanac", .module = almanac orelse return null },
    }) catch @panic("out of memory");
}

fn addImports(module: *std.Build.Module, imports: []const std.Build.Module.Import) void {
    for (imports) |import| module.addImport(import.name, import.module);
}

/// relic's development: its tests, helpers, examples and benchmarks, under
/// preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const preflight = tools.preflight;
    const package = relicPackage(b, target, optimize);
    const p = package.builder;
    const module = package.module("relic");
    // The modules a build asks for, asked before any is used: null until what
    // each needs is fetched, when Zig configures again. relic_net gives
    // relic_lfs the uplink its `server` takes.
    const net_module = net(package);
    const lfs_module = lfs(package);
    const airlock_dependency = p.dependency("airlock", .{ .target = target, .optimize = optimize });
    const conduit = p.dependency("conduit", .{ .target = target, .optimize = optimize }).module("conduit");

    //=====================================================================
    // Tests. The suite lives beside the code it tests, so the root module's
    // imports are what pull every file in. Fixtures are generated by the
    // `git` on the machine at test time, into a temporary directory; a
    // machine with no `git` skips those tests rather than failing them.
    //=====================================================================

    // The programs below that hold none of relic are fixtures, the same whatever mode the
    // suite is in: Debug, the quickest to compile. Eight of them took a hosted ReleaseSafe
    // compile job 155 s of CPU. The filter helper and the servers hold relic, and take its mode.
    const fixture_mode: std.lang.Optimize = .debug;

    // A second process is the only honest way to prove that a lock a
    // running git holds is refused rather than broken, so the suite spawns
    // one. Its path is compiled into the test binary rather than passed in
    // the environment, because nothing in this package reads one.
    const lock_helper = b.addExecutable(.{
        .name = "relic-lock-helper",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/lock.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    // A long-running filter process has to be a program for the same
    // reason: relic and git are each handed it as `filter.<driver>.process`
    // and what they store is compared.
    const filter_helper = b.addExecutable(.{
        .name = "relic-filter-helper",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/filter.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // relic's servers, as programs real git can be pointed at: its upload-pack
    // (`--upload-pack`), receive-pack (`--receive-pack`), upload-archive (`git
    // archive --exec`) and, as git-lfs ships no `git-lfs-transfer` server, relic_lfs's
    // transfer agent over the stand-in ssh; what git makes of each is compared with
    // what it makes of its own. With them a program that runs a repository's hooks.
    // One program, run by the name of the copy the run is handed
    // (src/testing/servers.zig): four, each compiled the relic module again.
    const servers = b.addExecutable(.{
        .name = "relic-servers",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/servers.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const server_copies = b.addWriteFiles();
    var server_paths: [5]std.Build.LazyPath = undefined;
    for (&server_paths, [_][]const u8{ "relic-upload-pack", "relic-receive-pack", "relic-upload-archive", "relic-lfs-transfer-helper", "relic-hooks-host" }) |*copy, name| {
        copy.* = server_copies.addCopyFile(servers.getEmittedBin(), b.fmt("{s}{s}", .{ name, target.result.exeFileExt() }));
    }

    // Hook fixtures use a native program on every target. Each copy reads
    // its own sidecar description, so git and relic run the same behaviour.
    const hook_fixture = b.addExecutable(.{
        .name = "relic-hook-fixture",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/hook.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    const fake_ssh = b.addExecutable(.{
        .name = "relic-fake-ssh",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/fake_ssh.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    const lfs_tool = b.addExecutable(.{
        .name = "relic-lfs-test-tool",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/lfs/tool.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    // A remote helper, for git and relic to be pointed at alike: git's
    // own `git-remote-testgit`, and one with `fetch` and `push`.
    const remote_helper = b.addExecutable(.{
        .name = "relic-remote-helper",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/remote_helper.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    // A custom LFS transfer agent, handed to git-lfs and to relic alike.
    const lfs_agent = b.addExecutable(.{
        .name = "relic-lfs-agent",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/lfs/agent.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });
    if (lazyModule(p, "strand", target, fixture_mode)) |strand| lfs_agent.root_module.addImport("strand", strand);

    // The fixtures that run a program run it with conduit, as relic does.
    const fixture_conduit = p.dependency("conduit", .{ .target = target, .optimize = fixture_mode }).module("conduit");
    for ([_]*std.Build.Step.Compile{ hook_fixture, fake_ssh, lfs_tool, remote_helper }) |fixture| fixture.root_module.addImport("conduit", fixture_conduit);

    const process_fixture = b.addExecutable(.{
        .name = "relic-process-fixture",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/process.zig"),
            .target = target,
            .optimize = fixture_mode,
        }),
    });

    const build_options = b.addOptions();
    // gpg-agent makes its sockets in its home, and a socket path holds at
    // most 104 bytes on macOS and 108 on Linux: under a checkout's own
    // `.zig-cache` a home is past that from a deep enough checkout. `/tmp`
    // keeps it short from any checkout. Windows' GnuPG has no such socket.
    const gnupg_fixture_root = b.option(
        []const u8,
        "gnupg-fixture-root",
        "A short directory for private GnuPG test homes (defaults to /tmp, .zig-cache/gpg on Windows)",
    ) orelse if (target.result.os.tag == .windows) ".zig-cache/gpg" else "/tmp";
    // A relative root is the checkout's, which the tests resolve at run
    // time (`testgit.checkout`): baked resolved, it would be the compiling
    // machine's.
    build_options.addOption([]const u8, "gnupg_fixture_root", gnupg_fixture_root);
    // A real `git-lfs-transfer` server — Scutiger's is the one git-lfs's
    // own suite uses — for the tests that prove relic's client against one
    // rather than against the suite's own; they skip without it.
    build_options.addOption([]const u8, "lfs_transfer_server", b.option(
        []const u8,
        "lfs-transfer-server",
        "A git-lfs-transfer server program to prove the pure-ssh client against",
    ) orelse "");
    // The test of a blob past 4 GiB takes minutes
    // and gigabytes of disk, so one suite runs it, the ReleaseSafe one on
    // Linux (`ci/workflow.json`'s `suite_args`). The tests' run is told, not
    // their compile, so the binary is the one every other run of it has.
    const large_objects = b.option(
        bool,
        "large-objects",
        "Run the test of a blob past 4 GiB (with -Doptimize=safe), which takes minutes and gigabytes of disk",
    ) orelse false;
    // The generated comparison with git (src/testing/compare.zig) draws some
    // dozen cases a test; this draws hundreds. The run is told, as above.
    const long_comparison = b.option(
        bool,
        "long-comparison",
        "Draw many times the cases of the generated comparison with git, which takes minutes a test (with a longer --test-timeout)",
    ) orelse false;
    // The hardened run is ReleaseSafe's suite again, on an allocator that finds a use of memory
    // given back: what it looks for is in the code a test reaches, not in how often it does. So it
    // and ReleaseFast's run leave out below what only repeats, and so does the interrupted suite in
    // ReleaseFast (`one_in`, src/testing/interrupted.zig). ReleaseSafe on Linux runs all of it in the
    // same tiers, and that is what lets these two: nothing goes from there.
    const hardened = b.user_input_options.contains("ci-hardened") and !b.user_input_options.contains("ci-tsan");
    // The ref formats the comparisons with git run in: both by default, and
    // a tier that leaves one to another tier says which it runs. ReleaseFast's
    // run and the hardened one take one each, beside ReleaseSafe's of both.
    // For src/testing/compare.zig that is more than a repeat: a run in one
    // format draws other repositories than a run in both.
    const formats_not_given: RefFormats = if (hardened) .reftable else if (optimize == .fast) .files else .both;
    const ref_formats = b.option(
        RefFormats,
        "ref-formats",
        "The ref formats the comparisons with git run in: files, reftable or both (the default, but for a ReleaseFast build, files, and the hardened run, reftable)",
    ) orelse formats_not_given;
    build_options.addOption(RefFormats, "ref_formats", ref_formats);
    // The crash sweeps (`src/testing/crash.zig`) run where they can find
    // something: ReleaseFast is ReleaseSafe's code with fewer checks, and
    // the coverage build only counts lines, so those two leave them out.
    // macOS runs them in Debug alone, the quick suite's too: Linux's do not stand in for them (Darwin's names, airlock's syncs there), and ReleaseSafe's one job has no time for them.
    const on_mac = target.result.os.tag == .macos;
    const crash_sweeps = optimize != .fast and !b.user_input_options.contains("ci-coverage") and (!on_mac or optimize == .debug);
    build_options.addOption(bool, "crash_sweeps", crash_sweeps);
    build_options.addOption(bool, "quick_crash_sweeps", crash_sweeps and on_mac);
    // FreeBSD runs five (`few` there): its names are Linux's, and only its syncs, a plain fsync of a file or a directory at every strength, are its own. The hardened run has the same five: a sweep is one operation, crashed at each of its writes.
    build_options.addOption(bool, "few_crash_sweeps", crash_sweeps and (target.result.os.tag == .freebsd or hardened));
    // The interrupted suite (`src/testing/interrupted.zig`) stops an operation at every step of its
    // own on Linux, and elsewhere, in ReleaseFast and in the coverage build at one in eleven.
    build_options.addOption(bool, "every_stop", target.result.os.tag == .linux and optimize != .fast and !b.user_input_options.contains("ci-coverage"));
    // The tests: `src/tests.zig`, which holds the core's files and names
    // their tests, with relic's public root compiled among them, and
    // relic_lfs's root, files and tests (`src/lfs_tests.zig`). It has
    // every name of `src/core.zig` and is its own `relic_core`, so the
    // files that reach the core through it reach these; its comptime check
    // holds its list to the core's. One module on purpose, where a
    // consumer's build is three: Zig tracks a file's `@import`s of files
    // eagerly, test blocks' included, and a file belongs to one module; the
    // core's production files import test helpers by path for their in-file
    // tests, and LFS's tests share those helpers, so a separate LFS test
    // module over the core module holds them twice and does not compile.
    // Which tests the binary holds: the whole suite, or its quick form, the
    // core's files with their own tests and none of the suites that compare
    // relic with git or sweep its crash and cancel points (macOS's crash
    // sweeps but for, above), which the ci tier runs (`ci/workflow.json`'s `suite_args`) and the release and
    // nightly tiers run whole; or the arch form, the tests of the files whose
    // results the instruction set can change (src/arch_tests.zig), which the
    // riscv64 machine runs under QEMU.
    const suite = b.option(Suite, "suite", "The tests the binary holds: whole (the default), quick, the files' own tests without the suites that compare relic with git, or arch, those of the files whose results the instruction set can change") orelse .whole;
    // shakedown, and airlock's seam built on it.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    filter_helper.root_module.addImport("relic", module);
    servers.root_module.addImport("relic", module);
    if (lfs_module) |made| servers.root_module.addImport("relic_lfs", made);
    servers.root_module.addImport("conduit", conduit);
    // The git the comparisons are held to, asked once before the tests run,
    // where they run.
    const held_git = b.addExecutable(.{ .name = "relic-held-git", .root_module = b.createModule(.{
        .root_source_file = p.path("src/testing/held_git.zig"),
        .target = target,
        .optimize = fixture_mode,
        .imports = &.{.{ .name = "conduit", .module = fixture_conduit }},
    }) });
    const ask_git = b.addRunArtifact(held_git);
    ask_git.has_side_effects = true;

    const test_step = b.step("test", "Run the relic tests");
    const check_step = b.step("check", "Compile everything without running it");
    // The suite is two binaries, or as many as `-Dtest-parts` says, compiled at once, each with its
    // share of the tests: the compile is mostly one thread's, so a job with cores to spare ends
    // sooner, for more CPU time in all, as every part compiles the code they share. x86_64-linux
    // ReleaseSafe took 370 s in one, 308 s in two with 11.4 GB between them, and 275 s in three
    // with 15.1 GB, which a hosted runner's 16 GB does not hold. A filtered run is one binary: the
    // filters name its tests.
    const asked = b.option([]const []const u8, "test-filter", "Select tests by name; repeat for multiple families") orelse &.{};
    const parts = b.option(usize, "test-parts", "The binaries the tests are compiled in, at once (2, the default)") orelse 2;
    // The arch form is one binary, a filter for each file its root names (`rootFilters`).
    const filters: []const []const []const u8 = if (suite == .arch)
        b.allocator.dupe([]const []const u8, &.{if (asked.len > 0) asked else rootFilters(b, p, "src/arch_tests.zig")}) catch @panic("out of memory")
    else if (parts > 1 and asked.len == 0) testParts(b, p, parts) else &.{asked};
    // The parts run one after another, each with the machine to itself, as the one binary has.
    var last_tests: ?*std.Build.Step = null;
    const suite_compiles = b.allocator.alloc(*std.Build.Step.Compile, filters.len) catch @panic("out of memory");
    // The tests ThreadSanitizer runs (`Config.hardened.tsan_step`): those of the files
    // src/concurrent_tests.zig names, where relic's code runs work at once, one binary after the
    // suite's parts, which the suite holds and `test` does not run again.
    const concurrent_step = b.step("test-concurrent", "Run the tests of the code that starts tasks, groups or threads (bay dev hardened-tsan's)");
    for (0..filters.len + 1) |part| {
        const concurrent = part == filters.len;
        const test_module = p.createModule(.{
            .root_source_file = p.path(if (concurrent) "src/concurrent_tests.zig" else switch (suite) {
                .whole => "src/tests.zig",
                .quick => "src/quick_tests.zig",
                .arch => "src/arch_tests.zig",
            }),
            .target = target,
            .optimize = optimize,
            // The imports of the modules a consumer gets.
            .imports = moduleImports(p, target, optimize),
        });
        addImports(test_module, netPackages(p, target, optimize) orelse &.{});
        if (lazyModule(p, "strand", target, optimize)) |strand| test_module.addImport("strand", strand);
        test_module.addImport("relic_core", test_module);
        test_module.addImport("README.md", p.createModule(.{ .root_source_file = p.path("README.md") }));
        test_module.addImport("airlock.testing", airlock_build.testing(airlock_dependency, shakedown.module("shakedown")));
        test_module.addImport("shakedown", shakedown.module("shakedown"));
        // The fixtures the tests read, outside src/ and the paths a project fetches.
        test_module.addImport("testdata", p.createModule(.{ .root_source_file = p.path("testdata/root.zig") }));
        // Git for Windows' iconv as recorded, which the tables were written
        // from, and the record a Windows run holds that DLL to it with.
        test_module.addImport("git-for-windows-iconv.txt", p.createModule(.{ .root_source_file = p.path("tools/git-for-windows-iconv.txt") }));
        test_module.addImport("iconv_record", p.createModule(.{ .root_source_file = p.path("tools/iconv_record.zig"), .target = target, .optimize = optimize }));
        test_module.addOptions("build_options", build_options);

        const tests = b.addTest(.{
            .name = if (concurrent) "relic-concurrent-tests" else if (filters.len == 1) "relic-tests" else b.fmt("relic-tests-{d}", .{part + 1}),
            .root_module = test_module,
            .filters = if (!concurrent) filters[part] else if (asked.len > 0) asked else rootFilters(b, p, "src/concurrent_tests.zig"),
        });

        const run_tests = b.addRunArtifact(tests);
        // The programs the build makes for the suite, which the tests find by
        // the names `src/testing/helpers.zig` reads: handed to the run, not
        // named in `build_options`, so the tests' compile waits on none of them
        // and they compile beside it (127 s and 2.4 GB of a run's compile, ahead
        // of the tests'). preflight's runner puts each in the tests'
        // environment, absolute; the path resolves where the run runs.
        for ([_]struct { []const u8, std.Build.LazyPath }{
            .{ "LOCK_HELPER", lock_helper.getEmittedBin() },
            .{ "FILTER_HELPER", filter_helper.getEmittedBin() },
            .{ "UPLOAD_PACK_HELPER", server_paths[0] },
            .{ "RECEIVE_PACK_HELPER", server_paths[1] },
            .{ "UPLOAD_ARCHIVE_HELPER", server_paths[2] },
            .{ "LFS_TRANSFER_HELPER", server_paths[3] },
            .{ "HOOKS_HOST", server_paths[4] },
            .{ "HOOK_FIXTURE", hook_fixture.getEmittedBin() },
            .{ "FAKE_SSH_HELPER", fake_ssh.getEmittedBin() },
            .{ "LFS_TEST_TOOL", lfs_tool.getEmittedBin() },
            .{ "PROCESS_FIXTURE", process_fixture.getEmittedBin() },
            .{ "REMOTE_HELPER", remote_helper.getEmittedBin() },
            .{ "LFS_AGENT", lfs_agent.getEmittedBin() },
        }) |helper| run_tests.addPrefixedFileArg(b.fmt("--preflight-env=RELIC_{s}=", .{helper[0]}), helper[1]);
        // The checkout, handed to the run as the helpers are: a path baked
        // into the binary is the compile job's, which a job that runs
        // another's compile (macOS's, compiled on Linux) does not have. The
        // run starts in the checkout, where the helpers' relative paths
        // resolve; preflight's runner makes `.` absolute there. A source
        // path would be written absolute, the compiling machine's.
        run_tests.addArg("--preflight-env=RELIC_CHECKOUT=.");
        run_tests.step.dependOn(&ask_git.step);
        check_step.dependOn(&tests.step);
        if (concurrent) {
            concurrent_step.dependOn(&run_tests.step);
            continue;
        }
        // Told by its presence: `--preflight-env` hands a path, and this one is nobody's.
        if (large_objects) run_tests.addArg("--preflight-env=RELIC_LARGE_OBJECTS=.");
        if (long_comparison) run_tests.addArg("--preflight-env=RELIC_LONG_COMPARISON=.");
        suite_compiles[part] = tests;
        if (last_tests) |before| run_tests.step.dependOn(before);
        last_tests = &run_tests.step;
        test_step.dependOn(&run_tests.step);
    }

    // relic_net's contract, its root's test: the relic tests import nothing
    // of relic_net, and a module's test blocks run only where it is the
    // root, so relic_net, as a consumer gets it, is the root of its own.
    const net_core = coreModule(p, target, optimize);
    const net_root = netModule(p, target, optimize, net_core, lfsModule(p, target, optimize, net_core));
    const net_contract = b.addTest(.{ .name = "relic-net-contract", .root_module = net_root });
    test_step.dependOn(&b.addRunArtifact(net_contract).step);

    // Compiling without running: the step a cross-compilation check uses,
    // and the one an editor can keep warm. It covers the tests too, which
    // the default install step does not.
    check_step.dependOn(&net_contract.step);
    check_step.dependOn(&held_git.step);
    check_step.dependOn(&lock_helper.step);
    check_step.dependOn(&filter_helper.step);
    check_step.dependOn(&servers.step);
    check_step.dependOn(&hook_fixture.step);
    check_step.dependOn(&fake_ssh.step);
    check_step.dependOn(&lfs_tool.step);
    check_step.dependOn(&process_fixture.step);
    check_step.dependOn(&remote_helper.step);
    check_step.dependOn(&lfs_agent.step);

    //=====================================================================
    // Examples
    //
    // Built AND run, against the module a consumer gets. An example that is
    // only compiled proves the names still resolve; running it is what
    // proves the bytes are still the bytes. examples/usage.zig is also where
    // README.md's Usage block comes from -- see bay docs -- usage -- so the
    // snippet a reader copies cannot drift from code CI executes.
    //=====================================================================

    // The compiles beside the suite's that take a hosted job minutes, longest first: each holds
    // relic whole (2 m and 1 m each of release run 49664909515, where the next took 24 s).
    var long_compiles: std.ArrayList(*std.Build.Step.Compile) = .empty;
    long_compiles.appendSlice(b.allocator, &.{ servers, net_contract }) catch @panic("out of memory");
    const examples_step = b.step("examples", "Build and run the examples");
    for (example_sources) |source| {
        const example = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(source),
            .root_module = b.createModule(.{
                .root_source_file = p.path(source),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "relic", .module = module }},
            }),
        });
        b.installArtifact(example);
        check_step.dependOn(&example.step);
        const run = b.addRunArtifact(example);
        // An example writes where it runs: a directory of its own in the cache, never zig-out, which
        // a job that replays this run on another machine does not have.
        run.setCwd(b.tmpPath());
        examples_step.dependOn(&run.step);

        // The examples' own tests take shakedown, as the suite's do; the
        // examples themselves use relic alone.
        example.root_module.addImport("shakedown", shakedown.module("shakedown"));
        const example_tests = b.addTest(.{ .root_module = example.root_module });
        const run_example_tests = b.addRunArtifact(example_tests);
        if (target.result.os.tag == .windows) {
            // Zig inherits all inheritable Windows pipe handles at
            // spawn. Concurrent runners can keep each other's pipes open.
            run_example_tests.step.dependOn(last_tests.?); // safe: the suite is at least one binary
            run.step.dependOn(&run_example_tests.step);
        }
        examples_step.dependOn(&run_example_tests.step);
        check_step.dependOn(&example_tests.step);
        long_compiles.appendSlice(b.allocator, &.{ example, example_tests }) catch @panic("out of memory");
    }
    test_step.dependOn(examples_step);

    // The host's, but x86_64 Linux where the lint reads the types: the installer is then
    // linted on every machine as on a hosted one.
    const host = preflight.toolTarget(b);
    const setup = b.addExecutable(.{ .name = "ci-setup", .root_module = b.createModule(.{ .root_source_file = p.path("ci/setup.zig"), .target = host, .optimize = .safe }) });
    // The release the comparisons are held to, which setup installs.
    setup.root_module.addImport("git_release", b.createModule(.{ .root_source_file = p.path("src/testing/git_release.zig"), .target = host, .optimize = .safe }));
    const prepare = b.addRunArtifact(setup);
    prepare.addPassthruArgs();
    b.step("ci-setup", "Install cached Git and LFS tools").dependOn(&prepare.step);
    // The installer runs only on a hosted runner; its version reading and
    // its path file are proved everywhere, and with the tests, so on each
    // host's own file system: the source checks job, which runs
    // check-ci-setup, is Linux's alone, and Windows refused a path file
    // opened only to write (push run 44588375043). A test joins the tests
    // before addCi reads them below, so ci runs it under preflight's runner
    // (push run 44616529348 refused it, joined after: TestOutsideRunner).
    const setup_tests = b.addRunArtifact(b.addTest(.{ .root_module = setup.root_module }));
    b.step("check-ci-setup", "Test the hosted tool installer").dependOn(&setup_tests.step);
    test_step.dependOn(&setup_tests.step);
    // The record of an iconv the encodings' generator cannot run where it
    // writes the tables (Git for Windows', tools/iconv_record.zig): written
    // and read back on every host, with the tests for the same reason.
    const iconv_record_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = p.path("tools/iconv_record.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    test_step.dependOn(&iconv_record_tests.step);
    // What the source tree must keep, read as text (ci/source.zig): compiled without relic, in
    // seconds, so lint runs it on every commit; a head whose change seemed too small for the whole
    // suite reached the hosted runs with a file that one of these names.
    const source_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = p.path("ci/source.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }},
    }) }));
    source_tests.addArg("--preflight-env=RELIC_CHECKOUT=.");
    b.step("check-source", "Check what the source tree must keep, without compiling relic").dependOn(&source_tests.step);
    test_step.dependOn(&source_tests.step);

    // A project that depends on relic as a fetch gives it: one that calls `lfs`
    // and `net`, whose program names relic_lfs's entry points and relic_net's
    // network put in a `Means`; and one that calls neither, over `relic` alone
    // and from a store with none of the packages those two ask for.
    preflight.addConsumerCheck(b, p, .{
        .package = "relic",
        .program = p.path("ci/consumer.zig"),
        .modules = &.{"relic"},
        .functions = &.{ "lfs", "net" },
    });
    // The same program over the modules the functions made here, as part of
    // `check`, for every target: the check above builds for this machine.
    // A static library, not an object: an object must link cloak's assembly and
    // its Zig into one, and Zig 0.17's COFF linker cannot, so a Windows target
    // could not build it; an archive keeps them apart.
    const all_modules = b.addLibrary(.{ .linkage = .static, .name = "relic-consumer-net", .root_module = b.createModule(.{
        .root_source_file = p.path("ci/consumer.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    all_modules.root_module.addImport("relic", module);
    if (lfs_module) |made| all_modules.root_module.addImport("relic_lfs", made);
    if (net_module) |made| all_modules.root_module.addImport("relic_net", made);
    check_step.dependOn(&all_modules.step);
    // Only relic_net reaches the network's engines. A program over `relic`
    // alone, and one over `relic_lfs` too, every public declaration
    // referenced, compile with no uplink, cloak or almanac, as a program that never
    // calls `net` does: a name that reached either would not resolve. Part of
    // `check`.
    const offline_step = b.step("check-offline", "Prove a program that names no relic_net compiles none of the network's engines");
    for ([_]struct { []const u8, bool }{ .{ "src/testing/offline.zig", false }, .{ "src/testing/offline_lfs.zig", true } }) |proof| {
        const offline_core = coreModule(p, target, optimize);
        const offline = p.createModule(.{ .root_source_file = p.path(proof[0]), .target = target, .optimize = optimize });
        offline.addImport("relic", relicModule(p, target, optimize, offline_core));
        if (proof[1]) offline.addImport("relic_lfs", lfsModule(p, target, optimize, offline_core));
        const offline_check = b.addLibrary(.{ .linkage = .static, .name = std.Io.Dir.path.stem(proof[0]), .root_module = offline });
        offline_step.dependOn(&offline_check.step);
        check_step.dependOn(&offline_check.step);
    }

    // The encodings' deltas (the rule is `src/text/legacy.zig`'s): the generator runs
    // Apple's libiconv, so on macOS, reads glibc's from its source, and
    // Git for Windows' from a record of it made on Windows. As for the installer above, the
    // lint reads its types on every machine.
    const encodings = encodingsTool(b, p, host);
    if (host.result.os.tag == .macos) {
        encodings.root_module.linkSystemLibrary("iconv", .{});
        // musl's iconv, which a git built with musl converts through
        // (Alpine's, and the held git on riscv64): musl's own sources as
        // this Zig ships them, under names of their own (tools/musl_iconv.c),
        // compiled as Zig compiles musl's C library: without the undefined
        // behaviour traps its C gets by default, which musl's code is not
        // written to.
        encodings.root_module.addIncludePath(p.path("tools/musl"));
        encodings.root_module.addIncludePath(std.Build.LazyPath.zig_lib.path(b, "libc/musl/src"));
        encodings.root_module.addCSourceFile(.{ .file = p.path("tools/musl_iconv.c"), .flags = &.{ "-w", "-fno-sanitize=undefined" } });
        check_step.dependOn(&encodings.step);
    }
    const measure = b.addRunArtifact(encodings);
    measure.setCwd(p.path("."));
    if (b.option([]const u8, "glibc-source", "glibc's source, for the encodings step")) |source| measure.addArg(source);
    measure.addArg(b.option([]const u8, "windows-iconv", "Git for Windows' iconv, recorded by encodings-record, for the encodings step") orelse "tools/git-for-windows-iconv.txt");
    measure.addArg("src/text/legacy/tables.zig");
    measure.addArg("src/testing/legacy_disputes.zig");
    measure.has_side_effects = true;
    b.step("encodings", "Write src/text/legacy/tables.zig and the tests' src/testing/legacy_disputes.zig from Apple's libiconv, glibc's source (-Dglibc-source), musl's iconv as Zig ships it and Git for Windows' record (-Dwindows-iconv)").dependOn(&measure.step);
    // Apple's iconv recorded as the Windows test records Git for Windows'
    // (`-- apple <record file>`, on macOS): the record's own check.
    const record_iconv = b.addRunArtifact(encodings);
    record_iconv.setCwd(p.path("."));
    record_iconv.addArg("record");
    record_iconv.addPassthruArgs();
    record_iconv.has_side_effects = true;
    b.step("encodings-record", "Record Apple's libiconv as Git for Windows' is recorded, the record's own check (-- apple <record file>, on macOS)").dependOn(&record_iconv.step);

    // Last: the lint reads the types of the programs the build has made by now.
    preflight.addCi(b, p, .{
        .tests = test_step,
        // The job that compiles the suite apart starts its binaries at once, and the rest beside
        // them in chains: begun in the order Zig's build runner shuffles, the suite's one binary
        // waited 4 to 5 minutes of a 13-minute job behind small ones.
        .compiles = .{ .first = suite_compiles, .then = long_compiles.items },
        // The delta search runs its candidates on the caller's executor when
        // `PackOptions.threads` asks for more than one, and the suite writes
        // the same repository from two processes and two tasks at once.
        // Whether that is free of races is a claim a race detector can check
        // and a reader cannot: preflight's ThreadSanitizer build of the
        // tests of the code that starts tasks, groups or threads
        // (`test-concurrent`, src/concurrent_tests.zig), `bay dev
        // hardened-tsan`, each test's bound scaled for it.
        .hardened = .{ .tsan_step = "test-concurrent" },
        // The comparisons with git run on the riscv64 machine too, with
        // preflight's held git (ci/workflow.json `git`), already on the
        // machine; Alpine's ssh-keygen and gpg are the signing tests',
        // which a hosted Linux job requires (`testing/git.zig`'s
        // `signersRequired`). The LFS comparisons are held to git-lfs
        // 3.8.0, which Alpine's repositories do not carry (theirs is
        // 3.7.1): the release's own riscv64 build is a tree of its own, and
        // its own FreeBSD build the FreeBSD machine's, which has none.
        .vm_packages = &.{ "openssh-keygen", "gnupg" },
        .vm_trees = .{ .riscv64 = lfsTree(b, target, .riscv64), .freebsd = lfsTree(b, target, .freebsd) },
        // relic's own measurements of its own work, in bench/: `bay bench
        // -Doptimize=ReleaseFast` installs them under zig-out/bench, and `bay
        // bench` compiles them, so they keep up with the API. They run on a
        // quiet machine, never in CI; bench/README.md says how.
        .bench = .{
            .programs = &.{ .{ .name = "relic-regressions", .source = "bench/regressions.zig" }, .{ .name = "relic-rows", .source = "bench/rows.zig" } },
            .imports = &BenchImports(preflight.Bench.Imports).hook,
            .target = target,
            .optimize = optimize,
        },
    });
}

/// tools/encodings.zig built for `target`.
fn encodingsTool(b: *std.Build, p: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const xenoglyph = p.dependency("xenoglyph", .{ .target = target, .optimize = .safe }).module("xenoglyph");
    return b.addExecutable(.{ .name = "encodings", .root_module = b.createModule(.{
        .root_source_file = p.path("tools/encodings.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
        .imports = &.{
            .{ .name = "xenoglyph", .module = xenoglyph },
            .{ .name = "iconv_record", .module = b.createModule(.{ .root_source_file = p.path("tools/iconv_record.zig"), .target = target, .optimize = .safe }) },
            .{ .name = "legacy", .module = b.createModule(.{
                .root_source_file = p.path("src/text/legacy.zig"),
                .target = target,
                .optimize = .safe,
                .imports = &.{.{ .name = "xenoglyph", .module = xenoglyph }},
            }) },
        },
    }) });
}

/// The lazy package `name`'s module of the same name, or `null` until the
/// build has fetched the package, when it asks again.
fn lazyModule(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) ?*std.Build.Module {
    const dep = b.dependencyLazy(name, .{ .target = target, .optimize = optimize }) catch |err| switch (err) {
        error.LazyDependencyNeeded => return null,
    };
    return dep.module(name);
}

/// git-lfs's own build of the release the LFS comparisons are held to, at
/// `bin/git-lfs`, for `machine` (`vm_trees`): riscv64 Linux's or x86_64
/// FreeBSD's. Only a build for that machine's target fetches it: relic's
/// tiers build those targets for the machines alone, neither being one of
/// `ci/workflow.json`'s targets.
fn lfsTree(b: *std.Build, target: std.Build.ResolvedTarget, comptime machine: enum { riscv64, freebsd }) []const std.Build.LazyPath {
    const its = switch (machine) {
        .riscv64 => target.result.cpu.arch == .riscv64,
        .freebsd => target.result.os.tag == .freebsd,
    };
    if (!its) return &.{};
    const release = b.dependencyLazy("git_lfs_" ++ @tagName(machine), .{}) catch |err| switch (err) {
        error.LazyDependencyNeeded => return &.{},
    };
    const tree = b.addWriteFiles();
    _ = tree.addCopyFile(release.path("git-lfs"), "bin/git-lfs");
    return b.allocator.dupe(std.Build.LazyPath, &.{tree.getDirectory()}) catch @panic("out of memory");
}

/// The test filters of each of `count` binaries that hold the suite between them, each named test
/// in one. A test's name is its file's path under src/ and then `test.` or `decltest.`, so a
/// file's filters are those (`odb.pack.test.`); ci/source.zig holds every test to that form, as
/// one inside a container has the container's name between and would be in no part. Zig's filters
/// match anywhere in a name, so a file whose path ends another's (`fs.` and `lfs.`) goes in that
/// one's part. The parts are dealt by the files' sizes, the largest first to the lightest. src/
/// is read, not listed here as the examples are: the parts together are the whole suite whatever
/// it holds, and a file added or renamed configures the build again.
/// A filter for each file a root of named files names, src/concurrent_tests.zig or
/// src/arch_tests.zig (`_ = @import("transport/fetch.zig")` is `transport.fetch.test.`), so its
/// binary holds those files' tests whole and none of a file they reach: Zig takes the tests of
/// every file a root reaches, which put twice the named files' time under ThreadSanitizer
/// (commit/notes.zig alone 162 s). `check-source` holds the names to what no other file's
/// tests answer (ci/source.zig).
fn rootFilters(b: *std.Build, p: *std.Build, sub_path: []const u8) []const []const u8 {
    const io = b.graph.io;
    const a = b.allocator;
    const path = p.root.join(a, sub_path) catch @panic("out of memory");
    b.dependOnFileContents(fromHere(b, path));
    const source = path.root_dir.handle.readFileAlloc(io, path.sub_path, a, .limited(1024 * 1024)) catch |err| std.debug.panic("{s}: {t}", .{ sub_path, err });
    var filters: std.ArrayList([]const u8) = .empty;
    const opening = "_ = @import(\"";
    var rest = source;
    while (std.mem.find(u8, rest, opening)) |at| {
        rest = rest[at + opening.len ..];
        const file = rest[0 .. std.mem.findScalar(u8, rest, '"') orelse std.debug.panic("{s}: an import without its end", .{sub_path})];
        const stem = std.mem.cutSuffix(u8, file, ".zig") orelse std.debug.panic("{s}: {s} is no .zig file", .{ sub_path, file });
        const dotted = a.dupe(u8, stem) catch @panic("out of memory");
        std.mem.replaceScalar(u8, dotted, '/', '.');
        filters.append(a, b.fmt("{s}.test.", .{dotted})) catch @panic("out of memory");
    }
    if (filters.items.len == 0) std.debug.panic("{s} names no file", .{sub_path});
    return filters.items;
}

/// `path`, a package's, from the working directory, as Zig finds every other file of a package:
/// it looks for a fetched one's `path(...)` below the build file's directory, where bay's is not.
fn fromHere(b: *std.Build, path: std.Build.Cache.Path) std.Build.LazyPath {
    return b.graph.cwdRelativePath(path.toString(b.graph.arena) catch @panic("out of memory"));
}

fn testParts(b: *std.Build, p: *std.Build, count: usize) []const []const []const u8 {
    const File = struct {
        name: []const u8,
        size: u64,
        /// The first file of those that go with this one.
        group: usize,

        fn under(build_: *std.Build, package: *std.Build, files: *std.ArrayList(@This()), path: []const u8, prefix: []const u8) void {
            const io = build_.graph.io;
            const a = build_.allocator;
            const root = package.root.join(a, path) catch @panic("out of memory");
            build_.dependOnDirectoryContents(fromHere(build_, root));
            var directory = root.root_dir.handle.openDir(io, root.sub_path, .{ .iterate = true }) catch |err| std.debug.panic("{s}: {t}", .{ path, err });
            defer directory.close(io);
            var entries = directory.iterate();
            while (entries.next(io) catch |err| std.debug.panic("{s}: {t}", .{ path, err })) |entry| switch (entry.kind) {
                .directory => under(build_, package, files, build_.fmt("{s}/{s}", .{ path, entry.name }), build_.fmt("{s}{s}.", .{ prefix, entry.name })),
                .file => if (std.mem.cutSuffix(u8, entry.name, ".zig")) |stem| {
                    const stat = directory.statFile(io, entry.name, .{}) catch |err| std.debug.panic("{s}/{s}: {t}", .{ path, entry.name, err });
                    files.append(a, .{ .name = build_.fmt("{s}{s}.", .{ prefix, stem }), .size = stat.size, .group = 0 }) catch @panic("out of memory");
                },
                else => {},
            };
        }

        fn byName(_: void, x: @This(), y: @This()) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    };
    const Group = struct {
        first: usize,
        size: u64,

        fn larger(_: void, x: @This(), y: @This()) bool {
            return x.size > y.size or (x.size == y.size and x.first < y.first);
        }
    };
    const a = b.allocator;
    var found: std.ArrayList(File) = .empty;
    File.under(b, p, &found, "src", "");
    const files = found.items;
    // A directory lists in any order: the parts are the same on every machine.
    std.mem.sort(File, files, {}, File.byName);
    for (files, 0..) |*file, i| file.group = i;
    for (files) |*inner| for (files) |*outer| if (inner.group != outer.group and std.mem.endsWith(u8, outer.name, inner.name)) {
        // Both read before any is written: `inner` and `outer` are among those that move.
        const from = @max(inner.group, outer.group);
        const to = @min(inner.group, outer.group);
        for (files) |*each| if (each.group == from) {
            each.group = to;
        };
    };
    // A file's filter takes no test of another group's, which may be another part's.
    for (files) |inner| for (files) |outer| std.debug.assert(inner.group == outer.group or !std.mem.endsWith(u8, outer.name, inner.name));
    var groups: std.ArrayList(Group) = .empty;
    for (files, 0..) |file, i| if (file.group == i) groups.append(a, .{ .first = i, .size = 0 }) catch @panic("out of memory");
    for (files) |file| for (groups.items) |*group| if (group.first == file.group) {
        group.size += file.size;
    };
    std.mem.sort(Group, groups.items, {}, Group.larger);
    const parts = a.alloc(std.ArrayList([]const u8), count) catch @panic("out of memory");
    const sizes = a.alloc(u64, count) catch @panic("out of memory");
    @memset(parts, .empty);
    @memset(sizes, 0);
    for (groups.items) |group| {
        const lightest = std.mem.findMin(u64, sizes);
        sizes[lightest] += group.size;
        for (files) |file| if (file.group == group.first) parts[lightest].appendSlice(a, &.{ b.fmt("{s}test.", .{file.name}), b.fmt("{s}decltest.", .{file.name}) }) catch @panic("out of memory");
    }
    const filters = a.alloc([]const []const u8, count) catch @panic("out of memory");
    for (filters, parts) |*held, part| held.* = part.items;
    return filters;
}

/// Every example, listed rather than globbed: a build graph that scans a
/// directory is not reproducible from the manifest alone.
const example_sources = [_][]const u8{
    "examples/usage.zig",
};

/// relic as the development build has it: the package.
fn relicPackage(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Dependency {
    return b.dependency("relic", .{ .target = target, .optimize = optimize });
}

/// preflight's hook for the benchmarks' modules (`Imports` is its
/// `Bench.Imports`): preflight makes the modules for each mode it builds
/// them in, after `dev` has returned.
fn BenchImports(comptime Imports: type) type {
    return struct {
        const hook: Imports = .{ .make = make };

        fn make(_: *const Imports, b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
            return benchImports(b, target, optimize);
        }
    };
}

/// The benchmarks' relic: `src/benchmark.zig`, in the mode the benchmark
/// builds in, over the `relic`, `relic_lfs` and `relic_net` modules and the
/// core beneath them, as a consumer gets them, and shakedown.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const p = relicPackage(b, target, optimize).builder;
    const core = coreModule(p, target, optimize);
    const lfs_module = lfsModule(p, target, optimize, core);
    const net_module = netModule(p, target, optimize, core, lfs_module);
    const module = b.createModule(.{ .root_source_file = p.path("src/benchmark.zig"), .target = target, .optimize = optimize, .imports = moduleImports(p, target, optimize) });
    addImports(module, netPackages(p, target, optimize) orelse &.{});
    module.addImport("relic_core", core.module);
    module.addImport("relic", relicModule(p, target, optimize, core));
    module.addImport("relic_lfs", lfs_module);
    module.addImport("relic_net", net_module);
    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "relic", .module = module }}) catch @panic("out of memory");
}
