//! Where the person's git reads its configuration from.
//!
//! A remote that works from a terminal works because of settings the person
//! never wrote into the repository: the credential helper their installer
//! put in the system file — `osxkeychain` from Homebrew, `manager` from git
//! for Windows — the `gh auth setup-git` lines in `~/.gitconfig`, an
//! `insteadOf` rewrite, a `core.sshCommand`. A library that reads only
//! `.git/config` asks the person to set up again what already works, and
//! this module is what spares them that.
//!
//! The library reads no environment of its own, so the caller hands in the
//! one to read, and the answer is git's: the system file is `GIT_CONFIG_SYSTEM`,
//! or none under `GIT_CONFIG_NOSYSTEM`, or wherever the person's own `git`
//! was built to look — which only that `git` knows, so it is asked, with
//! `git var GIT_CONFIG_SYSTEM`, when the caller grants `Programs`. The
//! global files are `GIT_CONFIG_GLOBAL`, or `$XDG_CONFIG_HOME/git/config`
//! (`~/.config/git/config`) and then `~/.gitconfig`, both read, the second
//! winning. And `GIT_CONFIG_COUNT` with its `GIT_CONFIG_KEY_<n>` and
//! `GIT_CONFIG_VALUE_<n>`, then `GIT_CONFIG_PARAMETERS` — where `git -c`
//! leaves its values for the programs it starts — are values above every
//! file, in that order.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const ctype = @import("../text.zig").ctype;
const quote = @import("../text.zig").quote;
const decimal = @import("../text.zig").decimal;
const shakedown = @import("shakedown");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const program = @import("../process.zig").program;
const config_mod = @import("config.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;

/// Errors from finding the configuration.
pub const Error = error{
    /// `GIT_CONFIG_COUNT` is not a number, or a `GIT_CONFIG_KEY_<n>` it
    /// promises is missing, or `GIT_CONFIG_PARAMETERS` is not quoted as git
    /// quotes it; git refuses all three.
    MalformedConfigEnvironment,
} || Allocator.Error || Io.Cancelable;

/// The files and values git would read, and in what order.
pub const Locations = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// The system file, when there is one to read. `null` under
    /// `GIT_CONFIG_NOSYSTEM`, and when no `git` could be asked and nothing
    /// in the environment names it — see `system_known`.
    system: ?[]const u8 = null,
    /// Whether `system` is git's answer rather than a guess left empty.
    system_known: bool = false,
    /// The global files in the order git reads them, only those that
    /// exist: the XDG one, then `~/.gitconfig`; or `GIT_CONFIG_GLOBAL`.
    global: []const []const u8 = &.{},
    /// The XDG one of them, when it is one: `config.Sources.xdg`.
    xdg: ?[]const u8 = null,
    /// The home directory, for `~/` in a value and an `includeIf`.
    home: ?[]const u8 = null,
    /// `$XDG_CONFIG_HOME/git`, or `~/.config/git`: `config.Sources.xdg_dir`.
    /// `GIT_CONFIG_GLOBAL` says nothing of it.
    xdg_dir: ?[]const u8 = null,
    /// `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`, then what
    /// `GIT_CONFIG_PARAMETERS` holds, for `Sources.pairs`.
    pairs: []const config_mod.Sources.Pair = &.{},

    /// Release everything.
    pub fn deinit(l: *Locations) void {
        l.arena.deinit();
        l.* = undefined;
    }

    /// The global file that is not the XDG one — `~/.gitconfig`, or
    /// `GIT_CONFIG_GLOBAL` — for the `global` slot of `config.Sources`.
    pub fn globalFile(l: *const Locations) ?[]const u8 {
        if (l.global.len == 0) return null;
        const last = l.global[l.global.len - 1];
        if (l.xdg) |x| if (x.ptr == last.ptr) return null;
        return last;
    }

    /// `config.Sources` for these files, values and home, without a
    /// repository's own: the `user_config` of `Repository.OpenOptions`,
    /// `Repository.CreateOptions` and `transport.clone.Options`. The paths
    /// are borrowed from `l`, and as the environment gives them: one that is
    /// relative there is taken from the process's current directory, as
    /// git takes it.
    pub fn sources(l: *const Locations) config_mod.Sources {
        const cwd = Io.Dir.cwd();
        return .{
            .system = if (l.system) |p| .{ .dir = .of(cwd), .sub_path = p } else null,
            .xdg = if (l.xdg) |p| .{ .dir = .of(cwd), .sub_path = p } else null,
            .global = if (l.globalFile()) |p| .{ .dir = .of(cwd), .sub_path = p } else null,
            .pairs = l.pairs,
            .home = l.home,
            .xdg_dir = l.xdg_dir,
        };
    }
};

/// Where git would read configuration from for a person whose environment
/// is `environ`. With `programs`, their `git` is asked where its system
/// file is; without, only the environment can say.
pub fn locate(gpa: Allocator, io: Io, environ: *const Environ.Map, programs: ?program.Programs) Self.Error!Locations {
    var l: Locations = .{ .arena = .init(gpa) };
    errdefer l.arena.deinit();
    const arena = l.arena.allocator();

    l.home = environ.get("HOME") orelse if (builtin.target.os.tag == .windows) environ.get("USERPROFILE") else null;
    if (l.home) |h| l.home = try arena.dupe(u8, h);

    // The system file.
    // git's `git_env_bool`: a value that is no boolean is an error.
    const no_system = if (environ.get("GIT_CONFIG_NOSYSTEM")) |text|
        config_mod.parseBool(text) catch return error.MalformedConfigEnvironment
    else
        false;
    if (no_system) {
        l.system_known = true;
    } else if (environ.get("GIT_CONFIG_SYSTEM")) |path| {
        l.system = try arena.dupe(u8, path);
        l.system_known = true;
    } else if (programs) |p| {
        if (try askGit(arena, io, p, "GIT_CONFIG_SYSTEM")) |answer| {
            var lines = std.mem.tokenizeAny(u8, answer, "\r\n");
            if (lines.next()) |path| l.system = path;
            l.system_known = true;
        }
    }
    if (l.system) |path| {
        if (!try exists(io, path)) l.system = null;
    }

    // An empty one is as good as unset, git's `xdg_config_home`.
    const config_home = environ.get("XDG_CONFIG_HOME") orelse "";
    if (config_home.len != 0) {
        l.xdg_dir = try fs.beneath(arena, config_home, "git");
    } else if (l.home) |home| {
        l.xdg_dir = try fs.beneath(arena, home, ".config/git");
    }

    // The global files.
    var global: std.ArrayList([]const u8) = .empty;
    if (environ.get("GIT_CONFIG_GLOBAL")) |path| {
        if (path.len != 0 and try exists(io, path)) try global.append(arena, try arena.dupe(u8, path));
    } else {
        if (l.xdg_dir) |dir| {
            const path = try fs.beneath(arena, dir, "config");
            if (try exists(io, path)) {
                try global.append(arena, path);
                l.xdg = path;
            }
        }
        if (l.home) |home| {
            const path = try fs.beneath(arena, home, ".gitconfig");
            if (try exists(io, path)) try global.append(arena, path);
        }
    }
    l.global = try global.toOwnedSlice(arena);

    // Values above every file.
    var pairs: std.ArrayList(config_mod.Sources.Pair) = .empty;
    if (environ.get("GIT_CONFIG_COUNT")) |count_text| {
        // git's `strtoul(env, &endp, 10)`, all of it, and no more than an
        // `int` holds ("bogus count", "too many entries").
        const read = decimal.strtoul(count_text, 10, 64);
        if (read.end != count_text.len or read.value > std.math.maxInt(i32)) return error.MalformedConfigEnvironment;
        const count: u32 = @intCast(read.value);
        for (0..count) |i| {
            const key = environ.get(try arena.print("GIT_CONFIG_KEY_{d}", .{i})) orelse
                return error.MalformedConfigEnvironment;
            const value = environ.get(try arena.print("GIT_CONFIG_VALUE_{d}", .{i})) orelse
                return error.MalformedConfigEnvironment;
            try pairs.append(arena, .{ .name = try arena.dupe(u8, key), .value = try arena.dupe(u8, value) });
        }
    }
    if (environ.get("GIT_CONFIG_PARAMETERS")) |text| {
        try pairs.appendSlice(arena, try parseParameters(arena, text));
    }
    l.pairs = try pairs.toOwnedSlice(arena);
    return l;
}

/// Read `GIT_CONFIG_PARAMETERS` as git's `parse_config_env_list` reads it:
/// single-quoted words apart by white space, each either `'name=value'`,
/// the old form, split at its first `=`, or `'name'='value'`, where the
/// name may hold `=`, or `'name'=`, a bare name. Inside quotes nothing is
/// special; `'\''` and `'\!'` put a quote or a `!` between two quoted
/// parts. Anything else is `MalformedConfigEnvironment`, as git says
/// "bogus format". The result is `arena`'s.
pub fn parseParameters(arena: Allocator, text: []const u8) Self.Error![]const config_mod.Sources.Pair {
    var out: std.ArrayList(config_mod.Sources.Pair) = .empty;
    var cur: ?usize = 0;
    while (cur) |at| {
        if (at >= text.len) break;
        const key = try quote.sqDequoteStep(arena, text, at) orelse return error.MalformedConfigEnvironment;
        var next = key.next;
        if (next == null or ctype.isSpace(text[next.?])) {
            // The old form, 'name=value'.
            const eq = std.mem.findScalar(u8, key.word, '=');
            const name = key.word[0 .. eq orelse key.word.len];
            if (name.len == 0) return error.MalformedConfigEnvironment;
            try out.append(arena, .{ .name = name, .value = if (eq) |e| key.word[e + 1 ..] else null });
        } else if (text[next.?] == '=') {
            const after = next.? + 1;
            var value: ?[]const u8 = null;
            if (after < text.len and text[after] == '\'') {
                const v = try quote.sqDequoteStep(arena, text, after) orelse return error.MalformedConfigEnvironment;
                if (v.next) |n| if (!ctype.isSpace(text[n])) return error.MalformedConfigEnvironment;
                value = v.word;
                next = v.next;
            } else if (after >= text.len or ctype.isSpace(text[after])) {
                next = after;
            } else return error.MalformedConfigEnvironment;
            try out.append(arena, .{ .name = key.word, .value = value });
        } else return error.MalformedConfigEnvironment;
        if (next) |n| {
            var k = n;
            while (k < text.len and ctype.isSpace(text[k])) k += 1;
            cur = k;
        } else cur = null;
    }
    return out.items;
}

/// Whether a configuration file is at `path`; a cancel is returned, never
/// taken for no file.
fn exists(io: Io, path: []const u8) Io.Cancelable!bool {
    disk_names.access(io, .cwd(), path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// `git var <name>`, run as the person runs git: the answer, or `null` when
/// git is not there, is older than the variable (2.42), or has no answer.
fn askGit(arena: Allocator, io: Io, programs: program.Programs, name: []const u8) Error!?[]const u8 {
    var outcome = program.run(arena, io, programs, .{
        .argv = &.{ "git", "var", name },
        .stderr = .ignore,
        .unset = &program.repository_variables,
    }, .{ .output = .limited(64 * 1024) }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (!outcome.succeeded()) return null;
    return outcome.stdout;
}

const testing = std.testing;
const testgit = @import("../testing/git.zig");

fn expectSameTestPath(gpa: Allocator, actual: []const u8, expected: []const u8) !void {
    if (builtin.target.os.tag != .windows) return testing.expectEqualStrings(expected, actual);
    const a = try gpa.dupe(u8, actual);
    defer gpa.free(a);
    const b = try gpa.dupe(u8, expected);
    defer gpa.free(b);
    std.mem.replaceScalar(u8, a, '\\', '/');
    std.mem.replaceScalar(u8, b, '\\', '/');
    try testing.expectEqualStrings(b, a);
}

test "the files are the ones git names, found from the person's environment" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    try home.dir.createDirPath(io, ".config/git");
    try home.dir.writeFile(io, .{ .sub_path = ".config/git/config", .data = "[x]\n\ta = xdg\n" });
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[x]\n\ta = home\n" });
    try home.dir.writeFile(io, .{ .sub_path = "system", .data = "[credential]\n\thelper = osxkeychain\n" });
    const system = try std.Io.Dir.path.join(gpa, &.{ home_path, "system" });
    defer gpa.free(system);

    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try env.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &env);
    try env.put("HOME", home_path);
    try testgit.noRepositoryAboveTests(&env);
    try env.put("GIT_CONFIG_SYSTEM", system);
    try env.put("GIT_CONFIG_COUNT", "1");
    try env.put("GIT_CONFIG_KEY_0", "core.sshCommand");
    try env.put("GIT_CONFIG_VALUE_0", "ssh -F none");

    var l = try locate(gpa, io, &env, .{ .environ = &env });
    defer l.deinit();
    try testing.expectEqualStrings(system, l.system.?);
    try expect.equal(@as(usize, 2), l.global.len);
    const xdg_path = try std.Io.Dir.path.join(gpa, &.{ home_path, ".config", "git", "config" });
    defer gpa.free(xdg_path);
    try expectSameTestPath(gpa, l.global[0], xdg_path);
    try testing.expect(std.mem.endsWith(u8, l.global[1], ".gitconfig"));
    try testing.expectEqualStrings("core.sshCommand", l.pairs[0].name);
    try testing.expectEqualStrings("ssh -F none", l.pairs[0].value.?);
    try testing.expectEqualStrings(l.global[0], l.xdg.?);
    try testing.expectEqualStrings(l.global[1], l.globalFile().?);
    try testing.expectEqualStrings(home_path, l.sources().home.?);
    const xdg_dir = try std.Io.Dir.path.join(gpa, &.{ home_path, ".config", "git" });
    defer gpa.free(xdg_dir);
    try expectSameTestPath(gpa, l.sources().xdg_dir.?, xdg_dir);

    // git itself names the same files, in the same order.
    var outcome = try program.run(gpa, io, .{ .environ = &env }, .{ .argv = &.{ "git", "var", "GIT_CONFIG_GLOBAL" }, .cwd = .{ .dir = .of(home.dir) } }, .{});
    defer outcome.deinit(gpa);
    if (outcome.succeeded()) {
        var lines = std.mem.tokenizeScalar(u8, outcome.stdout, '\n');
        for (l.global) |ours| try expectSameTestPath(gpa, ours, lines.next().?);
    }

    // Without leave to run git, and with no GIT_CONFIG_SYSTEM, the system
    // file is not guessed at.
    _ = env.swapRemove("GIT_CONFIG_SYSTEM");
    var bare = try locate(gpa, io, &env, null);
    defer bare.deinit();
    try testing.expect(bare.system == null);
    try testing.expect(!bare.system_known);
    // Asked, git says where it was built to look; and with no system
    // file wanted, there is none.
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    var none = try locate(gpa, io, &env, .{ .environ = &env });
    defer none.deinit();
    try testing.expect(none.system == null);
    try testing.expect(none.system_known);
}

test "an empty HOME is the root of the file system, never the current directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    // What `git var GIT_CONFIG_GLOBAL` prints for each HOME.
    const cases = [_]struct { home: []const u8, xdg: []const u8, own: []const u8 }{
        .{ .home = "", .xdg = "/.config/git/config", .own = "/.gitconfig" },
        .{ .home = "/", .xdg = "/.config/git/config", .own = "/.gitconfig" },
        .{ .home = "/home/ada", .xdg = "/home/ada/.config/git/config", .own = "/home/ada/.gitconfig" },
        .{ .home = "/home/ada/", .xdg = "/home/ada/.config/git/config", .own = "/home/ada/.gitconfig" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.xdg, try fs.beneath(arena, case.home, ".config/git/config"));
        try testing.expectEqualStrings(case.own, try fs.beneath(arena, case.home, ".gitconfig"));
    }
    if (builtin.target.os.tag == .windows) return;

    try testgit.requireGit(gpa, io);
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try env.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &env);
    try testgit.noRepositoryAboveTests(&env);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("HOME", "");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var outcome = try program.run(gpa, io, .{ .environ = &env }, .{ .argv = &.{ "git", "var", "GIT_CONFIG_GLOBAL" }, .cwd = .{ .dir = .of(tmp.dir) } }, .{});
    defer outcome.deinit(gpa);
    if (!outcome.succeeded()) return;
    var lines = std.mem.tokenizeScalar(u8, outcome.stdout, '\n');
    try testing.expectEqualStrings(cases[0].xdg, lines.next().?);
    try testing.expectEqualStrings(cases[0].own, lines.next().?);
}

/// `git config --list` in `env`, the command-line values alone, one per
/// line; `null` when git refuses them.
fn gitCommandValues(gpa: Allocator, io: Io, dir: Io.Dir, env: *const Environ.Map) !?[]u8 {
    var outcome = try program.run(gpa, io, .{ .environ = env }, .{
        .argv = &.{ "git", "config", "--list", "--show-scope" },
        .cwd = .{ .dir = .of(dir) },
        .stderr = .ignore,
    }, .{});
    defer outcome.deinit(gpa);
    if (!outcome.succeeded()) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, outcome.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "command\t")) try out.print(gpa, "{s}\n", .{line["command\t".len..]});
    }
    const values = try out.toOwnedSlice(gpa);
    return values;
}

/// The same list from relic's reading: the command-line entries as git
/// lists them.
fn relicCommandValues(gpa: Allocator, io: Io, pairs: []const config_mod.Sources.Pair) ![]u8 {
    var config = try config_mod.Config.open(gpa, io, .{ .pairs = pairs }, .{});
    defer config.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (config.entries.items) |e| {
        try out.print(gpa, "{s}", .{e.section});
        if (e.has_subsection) try out.print(gpa, ".{s}", .{e.subsection});
        try out.print(gpa, ".{s}", .{e.name});
        if (e.value) |v| try out.print(gpa, "={s}", .{v});
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "GIT_CONFIG_COUNT is read by strtoul and GIT_CONFIG_NOSYSTEM as a boolean, refused where git refuses them" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try env.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &env);
    try env.put("HOME", home_path);
    try testgit.noRepositoryAboveTests(&env);
    try env.put("XDG_CONFIG_HOME", home_path);
    try env.put("GIT_CONFIG_KEY_0", "x.a");
    try env.put("GIT_CONFIG_VALUE_0", "one");
    const Case = struct { count: []const u8, no_system: []const u8 = "1" };
    for ([_]Case{
        .{ .count = "1" },                       .{ .count = "" },           .{ .count = " 1" },
        .{ .count = "+1" },                      .{ .count = "01" },         .{ .count = "1x" },
        .{ .count = "-1" },                      .{ .count = "2147483648" }, .{ .count = "0", .no_system = "yes" },
        .{ .count = "0", .no_system = "maybe" },
    }) |case| {
        try env.put("GIT_CONFIG_COUNT", case.count);
        try env.put("GIT_CONFIG_NOSYSTEM", case.no_system);
        const theirs = try gitCommandValues(gpa, io, home.dir, &env);
        defer if (theirs) |t| gpa.free(t);
        var l = locate(gpa, io, &env, null) catch |err| {
            try expect.equal(error.MalformedConfigEnvironment, err);
            testing.expect(theirs == null) catch |e| {
                std.debug.print("git read count [{s}], no-system {s}\n", .{ case.count, case.no_system });
                return e;
            };
            continue;
        };
        defer l.deinit();
        const ours = try relicCommandValues(gpa, io, l.pairs);
        defer gpa.free(ours);
        testing.expect(theirs != null) catch |err| {
            std.debug.print("git refused count [{s}], no-system {s}\n", .{ case.count, case.no_system });
            return err;
        };
        try testing.expectEqualStrings(theirs.?, ours);
    }
}

test "GIT_CONFIG_PARAMETERS and GIT_CONFIG_COUNT are read as git reads them, both quotings, and refused where git refuses them" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try env.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &env);
    try env.put("HOME", home_path);
    try testgit.noRepositoryAboveTests(&env);
    try env.put("XDG_CONFIG_HOME", home_path);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    for ([_][]const u8{
        "'x.a=old' 'url.a=b.insteadof'='c' 'x.B'= 'x.q'='it'\\''s'",
        "'x.a'='1'   'x.b'='two words'\t'x.c=a=b'",
        "'x.e'\\!'x'='!'",
        "'x.bare'",
        "",
        "'x.a'=bad",
        "x.a=1",
        " 'x.a=1'",
        "'x.a",
        "'x.a'='1''x.b'='2'",
        "'=v'",
    }) |text| {
        try env.put("GIT_CONFIG_PARAMETERS", text);
        // A count's values come first, as git reads them.
        try env.put("GIT_CONFIG_COUNT", "1");
        try env.put("GIT_CONFIG_KEY_0", "x.a");
        try env.put("GIT_CONFIG_VALUE_0", "count");
        const theirs = try gitCommandValues(gpa, io, home.dir, &env);
        defer if (theirs) |t| gpa.free(t);
        var l = locate(gpa, io, &env, null) catch |err| {
            try expect.equal(error.MalformedConfigEnvironment, err);
            try testing.expect(theirs == null);
            continue;
        };
        defer l.deinit();
        const ours = relicCommandValues(gpa, io, l.pairs) catch |err| {
            // A name git's own parse refuses as well.
            try expect.equal(error.InvalidKey, err);
            try testing.expect(theirs == null);
            continue;
        };
        defer gpa.free(ours);
        testing.expect(theirs != null) catch |err| {
            std.debug.print("git refused {s}, relic read:\n{s}", .{ text, ours });
            return err;
        };
        try testing.expectEqualStrings(theirs.?, ours);
    }
}

test "the XDG file and ~/.gitconfig are both read, the second winning, as git reads them" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home = testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    try home.dir.createDirPath(io, ".config/git");
    try home.dir.writeFile(io, .{ .sub_path = ".config/git/config", .data = "[x]\n\ta = xdg\n\tb = xdg only\n" });
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[x]\n\ta = home\n" });
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try env.put("PATH", path);
    try testgit.keepSystemVariables(gpa, &env);
    try env.put("HOME", home_path);
    try testgit.noRepositoryAboveTests(&env);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    var l = try locate(gpa, io, &env, null);
    defer l.deinit();
    var config = try config_mod.Config.open(gpa, io, l.sources(), .{});
    defer config.deinit();
    for ([_][]const u8{ "x.a", "x.b" }) |name| {
        var outcome = try program.run(gpa, io, .{ .environ = &env }, .{
            .argv = &.{ "git", "config", "--get-all", name },
            .cwd = .{ .dir = .of(home.dir) },
            .unset = &program.repository_variables,
        }, .{});
        defer outcome.deinit(gpa);
        const values = try config.all(name);
        defer gpa.free(values);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        for (values) |v| try joined.print(gpa, "{s}\n", .{v});
        try testing.expectEqualStrings(outcome.stdout, joined.items);
    }
    try testing.expectEqualStrings("home", config.get("x.a").?);

    // An empty `XDG_CONFIG_HOME` is as good as unset.
    try env.put("XDG_CONFIG_HOME", "");
    var emptied = try locate(gpa, io, &env, null);
    defer emptied.deinit();
    var again = try config_mod.Config.open(gpa, io, emptied.sources(), .{});
    defer again.deinit();
    var outcome = try program.run(gpa, io, .{ .environ = &env }, .{
        .argv = &.{ "git", "config", "--get-all", "x.b" },
        .cwd = .{ .dir = .of(home.dir) },
        .unset = &program.repository_variables,
    }, .{});
    defer outcome.deinit(gpa);
    try testing.expectEqualStrings("xdg only\n", outcome.stdout);
    try testing.expectEqualStrings("xdg only", again.get("x.b") orelse "");
}

test "fuzz: any GIT_CONFIG_PARAMETERS is read into pairs or refused by name" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var buf: [256]u8 = undefined;
            const text = buf[0..shakedown.gen.intRange(case.source, usize, 0, buf.len)];
            case.source.bytes(text);
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const pairs = parseParameters(arena.allocator(), text) catch |err| switch (err) {
                error.MalformedConfigEnvironment => return,
                else => return err,
            };
            for (pairs) |p| try testing.expect(p.name.len <= text.len);
        }
    }.one, .{});
}

test "GIT_CONFIG_PARAMETERS in both forms, a bare name and a quoted quote read as these pairs" {
    const Pair = config_mod.Sources.Pair;
    const cases = [_]struct { text: []const u8, pairs: []const Pair }{
        .{ .text = "'a.b'='c'", .pairs = &.{.{ .name = "a.b", .value = "c" }} },
        .{ .text = "'a.b=c' 'd.e'=", .pairs = &.{ .{ .name = "a.b", .value = "c" }, .{ .name = "d.e", .value = null } } },
        .{ .text = "'x'\\''y'", .pairs = &.{.{ .name = "x'y", .value = null }} },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const pairs = try parseParameters(arena.allocator(), c.text);
        try expect.equal(c.pairs.len, pairs.len);
        for (c.pairs, pairs) |want, got| {
            try testing.expectEqualStrings(want.name, got.name);
            if (want.value) |v| try testing.expectEqualStrings(v, got.value.?) else try testing.expect(got.value == null);
        }
    }
}

test "a cancel that lands in asking whether a configuration file is there is returned, not taken for no file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var home = testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    try home.dir.createDirPath(io, ".config/git");
    try home.dir.writeFile(io, .{ .sub_path = ".config/git/config", .data = "[x]\n\ta = xdg\n" });
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[x]\n\ta = home\n" });
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home_path);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const Locate = struct {
        env: *const Environ.Map,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(c: *@This(), run_io: Io) !void {
            var l = try locate(testing.allocator, run_io, c.env, null);
            l.deinit();
        }
        pub fn check(_: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var c: Locate = .{ .env = &env };
    try testing_io.everyCancel(gpa, io, &c);
}

const testing_io = @import("../testing/io.zig");
