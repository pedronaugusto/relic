//! Native LFS filtering. Checkout knows only the native filter protocol;
//! this provider owns LFS commands, pointers, stores and batched fetches.
const std = @import("std");
const aegis = @import("aegis");
const shakedown_mod = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const core = @import("relic_core");
const config = core.config;
const native = core.checkout.native;
const filter = core.checkout.filter;
const repo = core.repo;
const lfs = @import("lfs.zig");
const lfs_input = @import("input.zig");
const lfs_settings = @import("settings.zig");
const testing = std.testing;
pub const Error = native.Error || repo.Repository.LoadFiltersError;
pub const Options = struct {
    fetch: ?*lfs.Fetcher = null,
    skip_smudge: bool = false,
    interface: native.Provider = .{ .vtable = &.{ .load = loadDriver } },
};

/// Load native LFS and configured program filters for one operation. The
/// fetcher and repository directories remain borrowed until driver deinit.
pub fn load(gpa: Allocator, io: Io, repository: *repo.Repository, options: Options) Error!filter.Drivers {
    const text = try repository.lfsconfigText(io);
    defer if (text) |bytes| repository.allocator().free(bytes);
    return filter.Drivers.load(gpa, io, repository.configuration(), .{ .common = .of(repository.commonDirectory()), .work = if (repository.workDirectory()) |dir| .of(dir) else null, .shared = repository.sharedPermissions() }, .{
        .native_provider = provider(&options),
        .skip_smudge = options.skip_smudge,
        .config_text = text,
    });
}

/// `options` is borrowed only during loading. The returned driver copies it.
pub fn provider(options: *const Options) *const native.Provider {
    return &options.interface;
}

fn loadDriver(p: *const native.Provider, gpa: Allocator, _: Io, configuration: *const config.Config, options: native.LoadOptions) native.Error!native.Driver {
    const with: *const Options = @fieldParentPtr("interface", p);
    const backend = try gpa.create(Backend);
    errdefer gpa.destroy(backend);
    var commands: native.Commands = .{};
    commands.clean = configuration.get("filter.lfs.clean");
    commands.smudge = configuration.get("filter.lfs.smudge");
    commands.process = configuration.get("filter.lfs.process");
    var lfs_config: lfs_settings.Settings = try .parse(gpa, configuration, options.config_text);
    defer lfs_config.deinit();
    backend.* = .{
        .gpa = gpa,
        .fetch = with.fetch,
        .lfs = try lfs.Lfs.load(gpa, &lfs_config, .{
            .common_dir = options.common_dir,
            .shared = options.shared,
            .skip_smudge = options.skip_smudge or with.skip_smudge or (isGitLfs(commands) and skipsSmudge(commands)),
        }),
    };
    return .{ .name = "lfs", .context = backend, .vtable = &Backend.vtable };
}

const Backend = struct {
    gpa: Allocator,
    lfs: lfs.Lfs,
    fetch: ?*lfs.Fetcher,
    const vtable: native.Driver.VTable = .{ .accepts = accepts, .open = open, .retarget = retarget, .deinit = releaseContext };
    fn accepts(_: *const anyopaque, commands: native.Commands) bool {
        return isGitLfs(commands);
    }
    fn open(gpa: Allocator, _: Io, context: *anyopaque, options: native.SessionOptions) native.Error!native.Session {
        const session = try gpa.create(Session);
        session.* = .{ .gpa = gpa, .backend = @ptrCast(@alignCast(context)), .options = options, .arena = .init(gpa) }; // the driver context is the Backend its loader created
        return .{ .context = session, .vtable = &Session.vtable };
    }
    fn retarget(context: *anyopaque, dir: Io.Dir) void {
        const b: *Backend = @ptrCast(@alignCast(context)); // the driver context is the Backend its loader created
        b.lfs.store = .{ .base = .of(dir), .root = "lfs" };
    }
    fn releaseContext(_: Io, context: *anyopaque) void {
        const b: *Backend = @ptrCast(@alignCast(context)); // the driver context is the Backend its loader created
        const gpa = b.gpa;
        b.lfs.deinit();
        gpa.destroy(b);
    }
};

const Session = struct {
    gpa: Allocator,
    backend: *Backend,
    options: native.SessionOptions,
    arena: std.heap.ArenaAllocator,
    deferred: std.ArrayList(Deferred) = .empty,
    fetched: bool = false,
    next_deferred: usize = 0,
    /// The objects the fetcher was asked for: one it left missing is not
    /// asked for again.
    asked: std.AutoHashMapUnmanaged([64]u8, void) = .empty,
    lfs_pointers: u32 = 0,
    const Deferred = struct { path: []const u8, pointer: lfs.Pointer, pointer_bytes: []const u8 };
    const vtable: native.Session.VTable = .{ .clean = clean, .clean_file = cleanFile, .smudge = smudge, .canonical = canonical, .next_ready = nextReady, .fetch_ahead = fetchAhead, .fallbacks = fallbacks, .deinit = releaseContext };
    fn get(context: *anyopaque) *Session {
        const s: *Session = @ptrCast(@alignCast(context)); // the session context is the Session open created
        return s;
    }
    fn clean(a: Allocator, io: Io, context: *anyopaque, input: native.CleanInput) native.Error![]const u8 {
        return get(context).lfsClean(a, io, input.bytes, input.storing);
    }
    fn cleanFile(a: Allocator, io: Io, context: *anyopaque, input: native.FileInput) native.Error![]const u8 {
        return get(context).lfsCleanFile(a, io, input.path, input.storing);
    }
    fn smudge(a: Allocator, io: Io, context: *anyopaque, input: native.SmudgeInput) native.Error!native.Content {
        return get(context).lfsSmudge(a, io, input.path, input.bytes, input.can_delay);
    }
    fn canonical(a: Allocator, _: *anyopaque, bytes: []const u8) native.Error!?[]const u8 {
        const pointer = lfs.Pointer.recognize(bytes) orelse return null;
        if (pointer.extension_count != 0) return error.NativeFilterExtensionUnsupported;
        const encoded = try encodePointer(a, &pointer);
        return encoded;
    }
    fn nextReady(_: Allocator, io: Io, context: *anyopaque) native.Error!?native.Ready {
        return get(context).nextDeferred(io);
    }
    fn fetchAhead(io: Io, context: *anyopaque, files: []const native.SmudgeInput) native.Error!bool {
        return get(context).fetchMissing(io, files);
    }
    fn fallbacks(context: *const anyopaque) u32 {
        const s: *const Session = @ptrCast(@alignCast(context)); // the session context is the Session open created
        return s.lfs_pointers;
    }
    fn releaseContext(_: Io, context: *anyopaque) void {
        const s: *Session = @ptrCast(@alignCast(context)); // the session context is the Session open created
        const gpa = s.gpa;
        s.deferred.deinit(gpa);
        s.asked.deinit(gpa);
        s.arena.deinit();
        gpa.destroy(s);
    }
    /// A file already a pointer is stored as it is, which is git-lfs's rule:
    /// cleaning twice changes nothing. One of `lfs.pointer_size_cutoff`
    /// bytes or more is content however it begins.
    fn lfsClean(s: *Session, a: Allocator, io: Io, bytes: []const u8, storing: native.Storing) native.Error![]const u8 {
        // Bytes that are no pointer are content, cleaned below.
        if (bytes.len < lfs.pointer_size_cutoff and lfs.Pointer.recognize(bytes) != null) return bytes;
        const l = &s.backend.lfs;
        if (l.extensions) return error.NativeFilterExtensionUnsupported;
        var source: Io.Reader = .fixed(bytes);
        const pointer = switch (storing) {
            .store => l.store.install(io, &source, null) catch |err| switch (err) {
                error.LfsObjectMismatch => return error.NativeFilterObjectMismatch,
                else => |e| return e,
            },
            .hash_only => lfs.hashOnly(&source) catch aegis.assert.never("a fixed reader over bytes in memory does not fail to read"),
        };
        return encodePointer(a, &pointer);
    }

    fn lfsCleanFile(s: *Session, a: Allocator, io: Io, path: []const u8, storing: native.Storing) native.Error![]const u8 {
        const l = &s.backend.lfs;
        if (l.extensions) return error.NativeFilterExtensionUnsupported;
        const file = try core.fs.disk_names.openFile(io, s.options.wt.get(), path, .{});
        defer file.close(io);
        var head: [lfs.pointer_size_cutoff]u8 = undefined;
        const n = try lfs_input.at(io, file, &head, 0);
        // As `lfsClean`: a file that fills the head is content.
        if (n < head.len and lfs.Pointer.recognize(head[0..n]) != null) return a.dupe(u8, head[0..n]);

        var buf: [64 * 1024]u8 = undefined;
        var reader = lfs_input.stream(io, file, &buf);
        const pointer = switch (storing) {
            .store => l.store.install(io, &reader.interface, null) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                error.LfsObjectMismatch => return error.NativeFilterObjectMismatch,
                else => |e| return e,
            },
            .hash_only => lfs.hashOnly(&reader.interface) catch return reader.err.?,
        };
        return encodePointer(a, &pointer);
    }

    fn encodePointer(a: Allocator, pointer: *const lfs.Pointer) Allocator.Error![]const u8 {
        var buf: [lfs.Pointer.max_encoded_len]u8 = undefined;
        return a.dupe(u8, pointer.encodeBuf(&buf) catch aegis.assert.never("a pointer clean makes carries no extensions, and its version, oid and size lines always fit"));
    }

    /// Fetch, in one batch, what the store lacks of the objects `files` are
    /// pointers to. Whether the fetcher was asked.
    fn fetchMissing(s: *Session, io: Io, files: []const native.SmudgeInput) native.Error!bool {
        if (s.backend.fetch == null) return false;
        const l = &s.backend.lfs;
        var wanted: std.ArrayList(lfs.Wanted) = .empty;
        defer wanted.deinit(s.gpa);
        for (files) |file| {
            const pointer = lfs.Pointer.recognize(file.bytes) orelse continue;
            if (pointer.size == 0 or pointer.extension_count != 0 or !l.settings.fetchAllowed(file.path)) continue;
            if (s.asked.contains(pointer.oid) or try l.store.contains(io, &pointer)) continue;
            try s.asked.put(s.gpa, pointer.oid, {});
            try wanted.append(s.gpa, .{ .path = file.path, .pointer = pointer });
        }
        if (wanted.items.len == 0) return false;
        try s.fetchWanted(io, wanted.items);
        return true;
    }

    fn fetchWanted(s: *Session, io: Io, wanted: []const lfs.Wanted) native.Error!void {
        const l = &s.backend.lfs;
        s.backend.fetch.?.fetch(io, &l.store, &l.settings, wanted) catch |err| switch (err) {
            error.LfsFetchFailed => return error.NativeFilterFetchFailed,
            else => |e| return e,
        };
    }

    /// Content that is not a pointer is passed through, and a pointer to
    /// nothing is the empty file. A pointer whose object is here is the
    /// object. One whose object is not is delayed where it may be, its
    /// object fetched with every other's, and has it fetched at once where
    /// not, as git-lfs's own smudge does; what is still missing then, or is
    /// not to be fetched, is written as the canonical pointer, which is
    /// git-lfs's own fallback.
    fn lfsSmudge(s: *Session, a: Allocator, io: Io, path: []const u8, bytes: []const u8, can_delay: bool) native.Error!native.Content {
        const pointer = lfs.Pointer.recognize(bytes) orelse return .{ .bytes = bytes };
        if (pointer.size == 0) return .{ .bytes = "" };
        if (pointer.extension_count != 0) return error.NativeFilterExtensionUnsupported;
        const l = &s.backend.lfs;
        if (try l.store.open(io, &pointer)) |file| return .{ .file = file };

        const delayed = s.backend.fetch != null and can_delay and l.settings.fetchAllowed(path);
        if (!delayed and try s.fetchMissing(io, &.{.{ .path = path, .bytes = bytes }})) {
            if (try l.store.open(io, &pointer)) |file| return .{ .file = file };
        }
        const content_allocator = if (delayed) s.arena.allocator() else a;
        const canonical_bytes = try encodePointer(content_allocator, &pointer);
        errdefer content_allocator.free(canonical_bytes);
        if (!l.settings.fetchAllowed(path)) {
            if (s.options.observer) |r| try r.missing(path, .{ .id = &pointer.oid, .size = pointer.size }, true);
            s.lfs_pointers += 1;
            return .{ .bytes = canonical_bytes };
        }
        if (delayed) {
            const arena = s.arena.allocator();
            try s.deferred.append(s.gpa, .{
                .path = try arena.dupe(u8, path),
                .pointer = pointer,
                .pointer_bytes = canonical_bytes,
            });
            return .delayed;
        }
        if (s.options.observer) |r| try r.missing(path, .{ .id = &pointer.oid, .size = pointer.size }, false);
        s.lfs_pointers += 1;
        return .{ .bytes = canonical_bytes };
    }

    fn nextDeferred(s: *Session, io: Io) native.Error!?native.Ready {
        if (s.deferred.items.len == 0) return null;
        const l = &s.backend.lfs;
        if (!s.fetched) {
            s.fetched = true;
            const wanted = try s.arena.allocator().alloc(lfs.Wanted, s.deferred.items.len);
            for (s.deferred.items, wanted) |d, *w| w.* = .{ .path = d.path, .pointer = d.pointer };
            try s.fetchWanted(io, wanted);
        }
        aegis.assert.invariant(s.next_deferred <= s.deferred.items.len, "the next deferred file is at most one past the last");
        if (s.next_deferred == s.deferred.items.len) return null;
        const d = s.deferred.items[s.next_deferred];
        s.next_deferred += 1;
        if (try l.store.open(io, &d.pointer)) |file| return .{ .path = d.path, .content = .{ .file = file } };
        if (s.options.observer) |r| try r.missing(d.path, .{ .id = &d.pointer.oid, .size = d.pointer.size }, false);
        s.lfs_pointers += 1;
        return .{ .path = d.path, .content = .{ .bytes = d.pointer_bytes } };
    }
};

/// Whether every command this driver names is one git-lfs itself writes
/// into a configuration: `git-lfs clean -- %f`, `git-lfs smudge -- %f`,
/// `git-lfs filter-process`, or their `--skip` forms. One set to nothing is
/// no one else's command.
pub fn isGitLfs(d: native.Commands) bool {
    if (d.clean) |line| if (line.len != 0 and !isGitLfsCommand(line, "clean")) return false;
    if (d.smudge) |line| if (line.len != 0 and !isGitLfsCommand(line, "smudge")) return false;
    if (d.process) |line| if (line.len != 0 and !isGitLfsCommand(line, "filter-process")) return false;
    return true;
}

/// Whether every pointer is left as it is: the smudge git-lfs was configured
/// with is its `--skip` form, or is set to nothing, as `git lfs clone` sets
/// it, `process` standing in for `smudge` where both are set.
pub fn skipsSmudge(d: native.Commands) bool {
    if (d.process orelse d.smudge) |line| if (line.len == 0) return true;
    for ([_]?[]const u8{ d.smudge, d.process }) |maybe| {
        const line = maybe orelse continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "--skip")) return true;
        }
    }
    return false;
}

/// Whether `line` is git-lfs run with `subcommand` and nothing else but the
/// arguments git-lfs itself puts there.
pub fn isGitLfsCommand(line: []const u8, subcommand: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const first = words.next() orelse return false;
    const base = std.Io.Dir.path.basenamePosix(first);
    if (std.mem.eql(u8, base, "git")) {
        const second = words.next() orelse return false;
        if (!std.mem.eql(u8, second, "lfs")) return false;
    } else if (!std.mem.eql(u8, base, "git-lfs") and !std.mem.eql(u8, base, "git-lfs.exe")) {
        return false;
    }
    const sub = words.next() orelse return false;
    if (!std.mem.eql(u8, sub, subcommand)) return false;
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "--") or std.mem.eql(u8, word, "%f") or std.mem.eql(u8, word, "--skip")) continue;
        return false;
    }
    return true;
}

test "git-lfs's own commands are recognised and a person's own are not" {
    try testing.expect(isGitLfsCommand("git-lfs clean -- %f", "clean"));
    try testing.expect(isGitLfsCommand("git-lfs smudge --skip -- %f", "smudge"));
    try testing.expect(isGitLfsCommand("git-lfs filter-process", "filter-process"));
    try testing.expect(isGitLfsCommand("/opt/bin/git-lfs filter-process --skip", "filter-process"));
    try testing.expect(isGitLfsCommand("git lfs clean -- %f", "clean"));
    try testing.expect(!isGitLfsCommand("git-lfs smudge -- %f", "clean"));
    try testing.expect(!isGitLfsCommand("git-lfs clean -- %f | tee log", "clean"));
    try testing.expect(!isGitLfsCommand("my-lfs clean %f", "clean"));
    const skipping: native.Commands = .{ .smudge = "git-lfs smudge --skip -- %f", .process = "git-lfs filter-process --skip" };
    try testing.expect(isGitLfs(skipping));
    try testing.expect(skipsSmudge(skipping));
    const emptied: native.Commands = .{ .clean = "git-lfs clean -- %f", .smudge = "", .process = "" };
    try testing.expect(isGitLfs(emptied));
    try testing.expect(skipsSmudge(emptied));
    try testing.expect(skipsSmudge(.{ .smudge = "" }));
    try testing.expect(skipsSmudge(.{ .smudge = "git-lfs smudge -- %f", .process = "" }));
    try testing.expect(!skipsSmudge(.{ .smudge = "", .process = "git-lfs filter-process" }));
    try testing.expect(!skipsSmudge(.{}));
}

/// Borrow the settings of a collection loaded by this provider.
pub fn settings(drivers: *const filter.Drivers) *const lfs.Settings {
    const driver = drivers.native_driver.?;
    aegis.assert.invariant(driver.vtable == &Backend.vtable, "the native driver of a collection this provider loaded is a Backend");
    const b: *const Backend = @ptrCast(@alignCast(driver.context)); // the driver was checked against Backend.vtable, so its context is a Backend
    return &b.lfs.settings;
}

test "native LFS selection owns settings, preserves custom commands and hash-only storage" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(gpa, "[filter \"lfs\"]\nprocess = git-lfs filter-process\n", .local);
    defer cfg.deinit();
    var ordinary = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{});
    defer ordinary.deinit(io);
    try testing.expect(ordinary.resolve("lfs") == .program);
    var options: Options = .{};
    var drivers = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{ .native_provider = provider(&options) });
    defer drivers.deinit(io);
    options.skip_smudge = true;
    try testing.expect(!settings(&drivers).skip_smudge);
    try testing.expect(drivers.resolve("lfs") == .native);
    const implementation = drivers.native_driver.?;
    try testing.expect(!implementation.accepts(.{ .clean = "my-lfs clean %f" }));
    const session = try implementation.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer session.deinit(io);
    const pointer_bytes = try session.clean(gpa, io, .{ .bytes = "large content", .storing = .hash_only });
    defer gpa.free(pointer_bytes);
    const pointer = lfs.Pointer.recognize(pointer_bytes) orelse return error.TestUnexpectedResult;
    const store: lfs.Store = .{ .base = .of(tmp.dir), .root = "lfs" };
    try testing.expect(!try store.contains(io, &pointer));
    const installed_bytes = try session.clean(gpa, io, .{ .bytes = "large content" });
    defer gpa.free(installed_bytes);
    try testing.expectEqualStrings(pointer_bytes, installed_bytes);
    try testing.expect(try store.contains(io, &pointer));
    var content = try session.smudge(gpa, io, .{ .path = "large.bin", .bytes = pointer_bytes });
    try testing.expect(content == .file);
    defer content.file.deinit(io);
    var buffer: [64]u8 = undefined;
    const n = try content.file.borrow().*.readPositionalAll(io, &buffer, 0);
    try testing.expectEqualStrings("large content", buffer[0..n]);
}

test "a clean keeps a pointer below 1024 bytes as it is, and stores a file of that length or more however it begins" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(gpa, "[filter \"lfs\"]\nprocess = git-lfs filter-process\n", .local);
    defer cfg.deinit();
    var options: Options = .{};
    var drivers = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{ .native_provider = provider(&options) });
    defer drivers.deinit(io);
    try testing.expect(drivers.resolve("lfs") == .native);
    const session = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer session.deinit(io);
    const store: lfs.Store = .{ .base = .of(tmp.dir), .root = "lfs" };

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var object: Io.Reader = .fixed("the object the pointer names");
    var encoded: [lfs.Pointer.max_encoded_len]u8 = undefined;
    const named = try (try lfs.hashOnly(&object)).encodeBuf(&encoded);
    for ([_]usize{ named.len, lfs.pointer_size_cutoff - 1, lfs.pointer_size_cutoff, 3 * lfs.pointer_size_cutoff }) |len| {
        errdefer std.debug.print("a file of {d} bytes\n", .{len});
        const bytes = try arena.alloc(u8, len);
        @memset(bytes, '\n');
        @memcpy(bytes[0..named.len], named);
        try tmp.dir.writeFile(io, .{ .sub_path = "a.bin", .data = bytes });
        const from_bytes = try session.clean(arena, io, .{ .bytes = bytes });
        const from_file = try session.cleanFile(arena, io, .{ .path = "a.bin" });
        try testing.expectEqualStrings(from_bytes, from_file);
        if (len < lfs.pointer_size_cutoff) {
            try testing.expectEqualStrings(bytes, from_bytes);
            continue;
        }
        var whole: Io.Reader = .fixed(bytes);
        const expected = try lfs.hashOnly(&whole);
        const got = lfs.Pointer.recognize(from_bytes) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(&expected.oid, &got.oid);
        try testing.expectEqual(@as(u64, len), got.size);
        try testing.expect(try store.contains(io, &expected));
    }
}

test "native LFS batches delayed files once and isolates session state" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(gpa, "", .local);
    defer cfg.deinit();
    const Fetch = struct {
        const Self = @This();
        calls: usize = 0,
        interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetch } },
        fn fetch(seam: *lfs.Fetcher, io_: Io, store: *const lfs.Store, _: *const lfs.Settings, wanted: []const lfs.Wanted) lfs.FetchError!void {
            const f: *Self = @fieldParentPtr("interface", seam);
            f.calls += 1;
            if (wanted.len != 2) return error.LfsFetchFailed;
            for (wanted) |w| {
                var source: Io.Reader = .fixed("payload");
                _ = store.install(io_, &source, &w.pointer) catch return error.LfsFetchFailed;
            }
        }
    };
    var fetch: Fetch = .{};
    const options: Options = .{ .fetch = &fetch.interface };
    var drivers = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{ .native_provider = provider(&options) });
    defer drivers.deinit(io);
    const session = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer session.deinit(io);
    var source: Io.Reader = .fixed("payload");
    const pointer = try lfs.hashOnly(&source);
    var buffer: [lfs.Pointer.max_encoded_len]u8 = undefined;
    const bytes = try pointer.encodeBuf(&buffer);
    try testing.expect((try session.smudge(gpa, io, .{ .path = "one", .bytes = bytes, .can_delay = true })) == .delayed);
    try testing.expect((try session.smudge(gpa, io, .{ .path = "two", .bytes = bytes, .can_delay = true })) == .delayed);
    for ([_][]const u8{ "one", "two" }) |path| {
        var ready = (try session.nextReady(gpa, io)).?;
        try testing.expectEqualStrings(path, ready.path);
        try testing.expect(ready.content == .file);
        ready.content.file.deinit(io);
    }
    try testing.expect((try session.nextReady(gpa, io)) == null);
    try testing.expectEqual(@as(usize, 1), fetch.calls);
    const fresh = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer fresh.deinit(io);
    try testing.expect((try fresh.nextReady(gpa, io)) == null);
    try testing.expectEqual(@as(u32, 0), fresh.fallbacks());
}

test "a file that cannot come late has its object fetched at once, and one left missing is asked for once" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(gpa, "[lfs]\n\tfetchexclude = kept.bin\n", .local);
    defer cfg.deinit();
    const Fetch = struct {
        const Self = @This();
        calls: usize = 0,
        interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetch } },
        /// Has `payload` and nothing else, and says nothing of the rest.
        fn fetch(seam: *lfs.Fetcher, io_: Io, store: *const lfs.Store, _: *const lfs.Settings, wanted: []const lfs.Wanted) lfs.FetchError!void {
            const f: *Self = @fieldParentPtr("interface", seam);
            f.calls += 1;
            for (wanted) |w| {
                var source: Io.Reader = .fixed("payload");
                _ = store.install(io_, &source, &w.pointer) catch |err| switch (err) {
                    error.LfsObjectMismatch => continue,
                    else => return error.LfsFetchFailed,
                };
            }
        }
    };
    var fetch: Fetch = .{};
    const options: Options = .{ .fetch = &fetch.interface };
    var drivers = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{ .native_provider = provider(&options) });
    defer drivers.deinit(io);
    const session = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer session.deinit(io);
    for ([_]struct { path: []const u8, content: []const u8, here: bool, calls: usize }{
        .{ .path = "kept.bin", .content = "payload", .here = false, .calls = 0 },
        .{ .path = "one.bin", .content = "payload", .here = true, .calls = 1 },
        .{ .path = "gone.bin", .content = "nobody has it", .here = false, .calls = 2 },
        .{ .path = "gone too.bin", .content = "nobody has it", .here = false, .calls = 2 },
    }) |case| {
        var source: Io.Reader = .fixed(case.content);
        const pointer = try lfs.hashOnly(&source);
        var buffer: [lfs.Pointer.max_encoded_len]u8 = undefined;
        const bytes = try pointer.encodeBuf(&buffer);
        var content = try session.smudge(gpa, io, .{ .path = case.path, .bytes = bytes });
        defer switch (content) {
            .file => |*file| file.deinit(io),
            .bytes => |text| gpa.free(text),
            .delayed => {},
        };
        try testing.expectEqual(case.here, content == .file);
        if (!case.here) try testing.expectEqualStrings(bytes, content.bytes);
        try testing.expectEqual(case.calls, fetch.calls);
    }
    try testing.expectEqual(@as(u32, 3), session.fallbacks());
}

test "native LFS propagates batched cancellation and releases pending state" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(gpa, "", .local);
    defer cfg.deinit();
    const Fetch = struct {
        const Self = @This();
        calls: usize = 0,
        interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetch } },
        fn fetch(seam: *lfs.Fetcher, _: Io, _: *const lfs.Store, _: *const lfs.Settings, _: []const lfs.Wanted) lfs.FetchError!void {
            const f: *Self = @fieldParentPtr("interface", seam);
            f.calls += 1;
            return error.Canceled;
        }
    };
    var fetch: Fetch = .{};
    const options: Options = .{ .fetch = &fetch.interface };
    var drivers = try filter.Drivers.load(gpa, io, &cfg, .{ .common = .of(tmp.dir), .work = .of(tmp.dir), .shared = .umask }, .{ .native_provider = provider(&options) });
    defer drivers.deinit(io);
    const session = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    var source: Io.Reader = .fixed("missing");
    const pointer = try lfs.hashOnly(&source);
    var buffer: [lfs.Pointer.max_encoded_len]u8 = undefined;
    try testing.expect((try session.smudge(gpa, io, .{ .path = "one", .bytes = try pointer.encodeBuf(&buffer), .can_delay = true })) == .delayed);
    try testing.expectError(error.Canceled, session.nextReady(gpa, io));
    try testing.expectEqual(@as(usize, 1), fetch.calls);
    session.deinit(io);
    const fresh = try drivers.native_driver.?.open(gpa, io, .{ .wt = .of(tmp.dir) });
    defer fresh.deinit(io);
    try testing.expect((try fresh.nextReady(gpa, io)) == null);
}

test "native LFS allocator failures release driver and pending delivery" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try config.Config.parseText(testing.allocator, "", .local);
    defer cfg.deinit();
    var no_resize = shakedown_mod.alloc.NoResize.init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn exercise(gpa: Allocator, dir: Io.Dir, configuration: *const config.Config) !void {
            const fetch = struct {
                fn run(_: *lfs.Fetcher, _: Io, _: *const lfs.Store, _: *const lfs.Settings, _: []const lfs.Wanted) lfs.FetchError!void {}
            };
            var fetcher: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetch.run } };
            const options: Options = .{ .fetch = &fetcher };
            var drivers = try filter.Drivers.load(gpa, testing.io, configuration, .{ .common = .of(dir), .work = .of(dir), .shared = .umask }, .{ .native_provider = provider(&options) });
            defer drivers.deinit(testing.io);
            const session = try drivers.native_driver.?.open(gpa, testing.io, .{ .wt = .of(dir) });
            defer session.deinit(testing.io);
            const bytes = try session.clean(gpa, testing.io, .{ .bytes = "unavailable", .storing = .hash_only });
            defer gpa.free(bytes);
            try testing.expect((try session.smudge(gpa, testing.io, .{ .path = "one", .bytes = bytes, .can_delay = true })) == .delayed);
            const ready = (try session.nextReady(gpa, testing.io)).?;
            try testing.expectEqualStrings(bytes, ready.content.bytes);
        }
    }.exercise, .{ tmp.dir, &cfg });
}
