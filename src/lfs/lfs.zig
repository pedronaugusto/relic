//! Git LFS, in process: the pointer a large file is stored as, the local
//! store its content lives in, and the clean and smudge that move between
//! the two.
//!
//! A repository keeps a large file out of its history by storing, in the
//! blob, a pointer of three short lines — a version, the SHA-256 of the
//! content, its size — and the content itself under `.git/lfs/objects`,
//! named by that SHA-256. A `filter=lfs` attribute is what says a path is
//! kept that way. The program that normally does the conversion is git-lfs,
//! run as a filter; this file does the same conversion without it, so a
//! repository that keeps its large files this way is read and written with
//! no program installed, and what it writes is byte for byte what git-lfs
//! writes: the same pointer, the same object at the same path.
//!
//! What a pointer is follows git-lfs's reader rather than the specification's
//! wording, because the question that matters is whether git-lfs would read
//! a blob as one. It looks at the first 1024 bytes, trims white space from
//! both ends, and asks for `version`, `oid` and `size` in that order; an
//! extension line may come before `size`; a carriage return before a line
//! feed is dropped; empty content is the pointer of an empty file. Anything
//! it would not read as a pointer is content, and is passed through.
//!
//! Checkout never fails for want of an object. A pointer whose object is not
//! in the store is written to the working tree as it stands and named in the
//! outcome, which is what git-lfs does when it is told to skip the download.
//! Fetching the object is a transfer over the network and belongs to whoever
//! holds the connection; `Fetcher` is where it plugs in.
//!
//! An LFS extension (`lfs.extension.<name>.clean`) is a program run around
//! the content, and a pointer that names one is refused by name rather than
//! smudged without it. Its object is moved to and from a server as any other.

const ErrorNamespace = @This();
const core = @import("relic_core");
const glob_mod = core.text.glob;
const fs = core.fs.engine;
const Self = @This();

// The modules relic's API puts under this one, as `relic.lfs.<name>`.

const std = @import("std");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const repeat = shakedown.corpus.repeat;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const config_mod = core.config;
const settings_mod = @import("settings.zig");

/// The version line every pointer written carries.
pub const spec_version = "https://git-lfs.github.com/spec/v1";

/// The versions a pointer may name and still be read: the public one and the
/// two it replaced.
pub const accepted_versions = [_][]const u8{
    "http://git-media.io/v/2",
    "https://hawser.github.com/spec/v1",
    spec_version,
};

/// How much of a blob is read when asking whether it is a pointer. A blob
/// this long or longer is never listed as one by git-lfs's scanners.
pub const pointer_size_cutoff = 1024;

/// The SHA-256 of nothing, which is the object an empty file would be.
pub const empty_oid: [64]u8 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".*;

/// A pointer: what an LFS-tracked file is stored as in the object database.
pub const Pointer = struct {
    /// The SHA-256 of the content, in lower-case hexadecimal.
    oid: [64]u8,
    /// The length of the content.
    size: u64,
    /// Extensions, lowest priority first. Their names borrow the bytes the
    /// pointer was decoded from.
    extensions: [max_extensions]Extension = undefined,
    extension_count: u8 = 0,

    /// One `ext-<priority>-<name> sha256:<oid>` line: a program applied to
    /// the content before it was stored.
    pub const Extension = struct {
        priority: u8,
        name: []const u8,
        oid: [64]u8,
    };

    /// Priorities are one digit, and no two may be the same.
    pub const max_extensions = 10;

    /// The longest encoding: the version line, ten extensions, the oid and a
    /// size.
    pub const max_encoded_len = 512 + max_extensions * (16 + 64 + 64);

    /// What bytes are, read as a pointer: the pointer, or why they are not
    /// one. Either reason is an ordinary answer, not a failure: git-lfs
    /// would not read the bytes as a pointer, and they are content.
    pub const Decoded = union(enum) {
        pointer: Pointer,
        /// No marker, a line with no space, a line after `size`, or no
        /// version.
        not_a_pointer,
        /// Shaped like a pointer, with a value that is not valid: a version
        /// that is not one of the three, an oid that is not sixty-four
        /// lower-case hexadecimal digits, a size that is not a count, an
        /// unknown key, or two extensions at one priority.
        bad_pointer,
    };

    /// The extensions, lowest priority first.
    pub fn exts(p: *const Pointer) []const Extension {
        return p.extensions[0..p.extension_count];
    }

    /// The pointer `bytes` are, or null where they are content: `decode`
    /// for a caller that asks only whether a blob or a file is an LFS
    /// pointer, not which rule it breaks (git-lfs's scanners and filters
    /// pass content over either way).
    pub fn recognize(bytes: []const u8) ?Pointer {
        return switch (decode(bytes)) {
            .pointer => |p| p,
            .not_a_pointer, .bad_pointer => null,
        };
    }

    /// Read `bytes` as git-lfs reads them: the first 1024, trimmed. No
    /// bytes at all are the empty file's pointer; blanks alone, which trim
    /// to nothing, carry no marker and are `.not_a_pointer`.
    pub fn decode(bytes: []const u8) Decoded {
        const head = bytes[0..@min(bytes.len, pointer_size_cutoff)];
        if (head.len == 0) return .{ .pointer = .{ .oid = empty_oid, .size = 0 } };
        const data = trimSpace(head);
        if (std.mem.find(u8, data, "git-media") == null and
            std.mem.find(u8, data, "hawser") == null and
            std.mem.find(u8, data, "git-lfs") == null)
        {
            return .not_a_pointer;
        }

        const keys = [_][]const u8{ "version", "oid", "size" };
        var values: [3][]const u8 = .{ "", "", "" };
        var ext_keys: [max_extensions][]const u8 = undefined;
        var ext_values: [max_extensions][]const u8 = undefined;
        var ext_count: usize = 0;
        var line: usize = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            // A carriage return before the line feed is not part of the
            // line, and an empty line is no line at all.
            const text = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
            if (text.len == 0) continue;
            const space = std.mem.findScalar(u8, text, ' ') orelse return .not_a_pointer;
            const key = text[0..space];
            const value = text[space + 1 ..];
            if (line >= keys.len) return .not_a_pointer;
            if (!std.mem.eql(u8, key, keys[line])) {
                if (!isExtensionKey(key)) return .bad_pointer;
                // The same key twice keeps the later value, and more distinct
                // keys than there are priorities cannot all be valid.
                for (ext_keys[0..ext_count], 0..) |seen, i| {
                    if (std.mem.eql(u8, seen, key)) {
                        ext_values[i] = value;
                        break;
                    }
                } else {
                    if (ext_count == max_extensions) return .bad_pointer;
                    ext_keys[ext_count] = key;
                    ext_values[ext_count] = value;
                    ext_count += 1;
                }
                continue;
            }
            values[line] = value;
            line += 1;
        }

        if (values[0].len == 0) return .not_a_pointer;
        for (accepted_versions) |version| {
            if (std.mem.eql(u8, values[0], version)) break;
        } else return .bad_pointer;
        if (line < 2) return .bad_pointer;
        var p: Pointer = .{
            .oid = parseOid(values[1]) orelse return .bad_pointer,
            .size = parseSize(values[2]) orelse return .bad_pointer,
        };

        for (ext_keys[0..ext_count], ext_values[0..ext_count]) |key, value| {
            const priority = key["ext-".len] - '0';
            for (p.exts()) |existing| {
                if (existing.priority == priority) return .bad_pointer;
            }
            p.extensions[p.extension_count] = .{
                .priority = priority,
                .name = key["ext-0-".len..],
                .oid = parseOid(value) orelse return .bad_pointer,
            };
            p.extension_count += 1;
        }
        std.sort.insertion(Extension, p.extensions[0..p.extension_count], {}, lowerPriority);
        return .{ .pointer = p };
    }

    /// The canonical bytes: the version, the extensions by priority, the oid
    /// and the size, each on a line of its own. A pointer to nothing is no
    /// bytes at all, which is what git-lfs writes for an empty file.
    pub fn encode(p: *const Pointer, w: *Io.Writer) Io.Writer.Error!void {
        if (p.size == 0) return;
        try w.print("version {s}\n", .{spec_version});
        for (p.exts()) |ext| try w.print("ext-{d}-{s} sha256:{s}\n", .{ ext.priority, ext.name, &ext.oid });
        try w.print("oid sha256:{s}\nsize {d}\n", .{ &p.oid, p.size });
    }

    /// `encode` into a buffer of the caller's. A pointer `decode` made always
    /// fits; one a caller made with longer extension names than that can be
    /// `error.PointerTooLong`.
    pub fn encodeBuf(p: *const Pointer, buf: *[max_encoded_len]u8) error{PointerTooLong}![]const u8 {
        aegis.assert.invariant(p.extension_count <= max_extensions, "p.extension_count <= max_extensions");
        var w: Io.Writer = .fixed(buf);
        p.encode(&w) catch return error.PointerTooLong;
        return w.buffered();
    }

    fn lowerPriority(_: void, a: Extension, b: Extension) bool {
        return a.priority < b.priority;
    }
};

/// `ext-`, one digit, `-`, then at least one word character; what follows
/// is part of the name.
fn isExtensionKey(key: []const u8) bool {
    if (key.len < "ext-0-a".len) return false;
    if (!std.mem.startsWith(u8, key, "ext-")) return false;
    if (!std.ascii.isDigit(key[4]) or key[5] != '-') return false;
    const c = key[6];
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A `sha256:` oid in lower-case hexadecimal, or null.
fn parseOid(value: []const u8) ?[64]u8 {
    const colon = std.mem.findScalar(u8, value, ':') orelse return null;
    if (!std.mem.eql(u8, value[0..colon], "sha256")) return null;
    const hex = value[colon + 1 ..];
    if (hex.len != 64) return null;
    for (hex) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return hex[0..64].*;
}

/// A signed decimal that fits in 63 bits and is not below zero, which is
/// what git-lfs's `strconv.ParseInt` accepts: `+6` and `-0` included.
fn parseSize(value: []const u8) ?u64 {
    var digits = value;
    var negative = false;
    if (digits.len > 0 and (digits[0] == '+' or digits[0] == '-')) {
        negative = digits[0] == '-';
        digits = digits[1..];
    }
    if (digits.len == 0) return null;
    var n: u64 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        const times = @mulWithOverflow(n, 10);
        if (times[1] != 0) return null;
        const plus = @addWithOverflow(times[0], c - '0');
        if (plus[1] != 0) return null;
        n = plus[0];
    }
    if (n > std.math.maxInt(i64)) return null;
    if (negative and n != 0) return null;
    return n;
}

/// Go's `bytes.TrimSpace`: ASCII white space, and the Unicode spaces encoded
/// as UTF-8, from both ends.
fn trimSpace(bytes: []const u8) []const u8 {
    var start: usize = 0;
    while (start < bytes.len) {
        const n = spaceAt(bytes[start..]);
        if (n == 0) break;
        start += n;
    }
    var end = bytes.len;
    while (end > start) {
        const n = spaceEndingAt(bytes[start..end]);
        if (n == 0) break;
        end -= n;
    }
    return bytes[start..end];
}

/// The length of the white space at the front of `bytes`, or zero.
fn spaceAt(bytes: []const u8) usize {
    const c = bytes[0];
    if (c < 0x80) return if (isAsciiSpace(c)) 1 else 0;
    const len = std.unicode.utf8ByteSequenceLength(c) catch return 0;
    if (len > bytes.len) return 0;
    const cp = codepoint(bytes[0..len]) orelse return 0;
    return if (isUnicodeSpace(cp)) len else 0;
}

/// The length of the white space at the end of `bytes`, or zero.
fn spaceEndingAt(bytes: []const u8) usize {
    const last = bytes[bytes.len - 1];
    if (last < 0x80) return if (isAsciiSpace(last)) 1 else 0;
    // A multi-byte space is two or three bytes long.
    var len: usize = 2;
    while (len <= 3 and len <= bytes.len) : (len += 1) {
        const seq = bytes[bytes.len - len ..];
        // A byte that begins no sequence begins none of either length.
        const want = std.unicode.utf8ByteSequenceLength(seq[0]) catch 0;
        if (want != len) continue;
        const cp = codepoint(seq) orelse return 0;
        return if (isUnicodeSpace(cp)) len else 0;
    }
    return 0;
}

/// The code point `seq` encodes, or null when it is not exactly one valid
/// UTF-8 sequence.
fn codepoint(seq: []const u8) ?u21 {
    const view = std.unicode.Utf8View.init(seq) catch return null;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return null;
    return if (it.i == seq.len) cp else null;
}

fn isAsciiSpace(c: u8) bool {
    return switch (c) {
        '\t', '\n', 0x0b, 0x0c, '\r', ' ' => true,
        else => false,
    };
}

fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// The local store: `<git common dir>/lfs/objects/<aa>/<bb>/<oid>`, or
/// under `lfs.storage`.
pub const Store = struct {
    /// What a relative `root` is resolved from: the repository's common
    /// directory, which its owner (the repository) keeps and closes.
    base: aegis.own.Unowned(Io.Dir),
    /// `lfs`, or `lfs.storage`, `/`-separated. An absolute path stands on
    /// its own.
    root: []const u8,
    /// What `core.sharedRepository` asks of the directories and objects
    /// the store makes, as git-lfs gives them the repository's permissions.
    shared: fs.Shared = .umask,

    /// The longest path `objectPath` writes.
    pub const max_path = std.Io.Dir.max_path_bytes;

    /// Errors from `objectPath`.
    pub const ObjectPathError = error{NameTooLong};

    /// Where an object lives, written into `buf`.
    pub fn objectPath(store: *const Store, buf: *[max_path]u8, oid: *const [64]u8) ObjectPathError![]const u8 {
        return std.mem.print(buf, "{s}/objects/{s}/{s}/{s}", .{ store.root, oid[0..2], oid[2..4], oid }) catch
            error.NameTooLong;
    }

    /// The object, opened for reading, when the store holds it at the size
    /// the pointer says. An object of any other size is not that object, and
    /// is `null` as a missing one is. The file is the caller's to close.
    pub fn open(store: *const Store, io: Io, pointer: *const Pointer) OpenError!?fs.OwnedFile {
        var buf: [max_path]u8 = undefined;
        const path = try store.objectPath(&buf, &pointer.oid);
        const file = store.base.get().openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |e| return e,
        };
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size != pointer.size) {
            file.close(io);
            return null;
        }
        return .init(file);
    }

    /// Errors from opening an object.
    pub const OpenError = error{NameTooLong} || Io.File.OpenError || Io.File.StatError;

    /// Whether the store holds the object at the size the pointer says.
    pub fn contains(store: *const Store, io: Io, pointer: *const Pointer) OpenError!bool {
        var file = (try store.open(io, pointer)) orelse return false;
        file.deinit(io);
        return true;
    }

    /// Errors from putting an object in the store.
    pub const InstallError = error{
        NameTooLong,
        /// The bytes are not the object `expected` named: another SHA-256,
        /// or another length. Nothing was installed.
        LfsObjectMismatch,
    } || Io.Reader.ShortError || Io.File.Writer.Error || Io.File.OpenError ||
        Io.Dir.CreateDirPathError || Io.Dir.RenameError || Io.File.StatError;

    /// Copy `source` to its end into the store, naming it by the SHA-256
    /// taken on the way in, and return its pointer.
    ///
    /// The bytes go into `<root>/tmp` and are renamed into place, so a
    /// reader never sees part of an object. An object already there at the
    /// right size is kept and the copy dropped. With `expected`, bytes that
    /// are not that object are `error.LfsObjectMismatch` and are not
    /// installed, which is what a fetch hands in. A read that fails is
    /// `error.ReadFailed`, and the reason is on the reader.
    pub fn install(store: *const Store, io: Io, source: *Io.Reader, expected: ?*const Pointer) InstallError!Pointer {
        var tmp_dir_buf: [max_path]u8 = undefined;
        const tmp_dir = std.mem.print(&tmp_dir_buf, "{s}/tmp", .{store.root}) catch return error.NameTooLong;
        try store.makeDirs(io, tmp_dir);
        var name_buf: [64]u8 = undefined;
        const name = fs.tempName(io, &name_buf, "relic-");
        var tmp_buf: [max_path]u8 = undefined;
        const tmp_path = std.mem.print(&tmp_buf, "{s}/{s}", .{ tmp_dir, name }) catch return error.NameTooLong;

        const file = try store.base.get().createFile(io, tmp_path, .{ .exclusive = true });
        var installed = false;
        // The install's error is the one to report; a temporary left in the store is what git-lfs prune removes.
        defer if (!installed) fs.removeLeftover(io, store.base.get(), tmp_path);

        var pointer: Pointer = undefined;
        {
            defer file.close(io);
            var out_buf: [64 * 1024]u8 = undefined;
            var fw = file.writer(io, &out_buf);
            pointer = copyHashing(source, &fw.interface) catch |err| switch (err) {
                error.ReadFailed => return error.ReadFailed,
                error.WriteFailed => return fw.err.?,
            };
            fw.interface.flush() catch return fw.err.?;
        }
        if (expected) |want| {
            if (!std.mem.eql(u8, &want.oid, &pointer.oid) or want.size != pointer.size) return error.LfsObjectMismatch;
        }

        installed = try store.place(io, tmp_path, &pointer);
        return pointer;
    }

    /// Errors from `place`.
    pub const PlaceError = OpenError || Io.Dir.CreateDirPathError || Io.Dir.RenameError;

    /// Rename the file at `path`, absolute or from `base`, whose bytes the
    /// caller has found to be the object `pointer` names, to the object's
    /// own, with the permissions the store gives its objects. Whether it was
    /// renamed: an object already there at the right size is kept, and the
    /// file is still the caller's.
    pub fn place(store: *const Store, io: Io, path: []const u8, pointer: *const Pointer) PlaceError!bool {
        if (try store.contains(io, pointer)) return false;
        var object_buf: [max_path]u8 = undefined;
        const object_path = try store.objectPath(&object_buf, &pointer.oid);
        try store.makeDirs(io, std.Io.Dir.path.dirnamePosix(object_path).?);
        try fs.adjustShared(io, store.base.get(), path, store.shared);
        try fs.rename(io, store.base.get(), path, object_path);
        return true;
    }

    /// Make `path`, a directory of the store as a path from `base`, and
    /// those above it, with the permissions the store gives.
    pub fn makeDirs(store: *const Store, io: Io, path: []const u8) Io.Dir.CreateDirPathError!void {
        return fs.makeDirs(io, store.base.get(), path, store.shared);
    }
};

/// The pointer of everything `source` holds, without storing it.
pub fn hashOnly(source: *Io.Reader) Io.Reader.ShortError!Pointer {
    return copyHashing(source, null) catch |err| switch (err) {
        error.ReadFailed => error.ReadFailed,
        error.WriteFailed => aegis.assert.never("with no sink there is nothing to write to"),
    };
}

fn copyHashing(source: *Io.Reader, sink: ?*Io.Writer) (Io.Reader.ShortError || Io.Writer.Error)!Pointer {
    var sha: Sha256 = .init(.{});
    var size: u64 = 0;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try source.readSliceShort(&buf);
        if (n == 0) break;
        sha.update(buf[0..n]);
        if (sink) |w| try w.writeAll(buf[0..n]);
        size += n;
        if (n < buf.len) break;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    sha.final(&digest);
    return .{ .oid = std.fmt.bytesToHex(digest, .lower), .size = size };
}

/// What decides which objects a checkout asks to have fetched, and whether
/// it asks at all.
pub const Settings = struct {
    /// `lfs.fetchinclude`: when there are any, only a path one of them names
    /// is fetched.
    fetch_include: []const FetchPattern = &.{},
    /// `lfs.fetchexclude`: a path one of these names is not fetched.
    fetch_exclude: []const FetchPattern = &.{},
    /// Leave every pointer as it is on checkout, fetching nothing: what
    /// `GIT_LFS_SKIP_SMUDGE` and `git-lfs smudge --skip` ask for.
    skip_smudge: bool = false,
    /// `lfs.url`, for whoever fetches.
    url: ?[]const u8 = null,

    /// Whether a checkout may ask for the object behind `path`. An object
    /// already in the store is used whatever this says; these settings only
    /// decide what is fetched.
    pub fn fetchAllowed(s: *const Settings, path: []const u8) bool {
        if (s.skip_smudge) return false;
        if (s.fetch_include.len > 0) {
            for (s.fetch_include) |*pattern| {
                if (pattern.matches(path)) break;
            } else return false;
        }
        for (s.fetch_exclude) |*pattern| {
            if (pattern.matches(path)) return false;
        }
        return true;
    }
};

/// One `lfs.fetchinclude` or `lfs.fetchexclude` pattern, as git-lfs reads
/// it: a pattern names a path or a directory the path is under. Without a
/// slash it names any one component at any depth; with one, or with a
/// leading one, it is matched from the top. A trailing slash changes
/// nothing, and a backslash that escapes nothing is a slash.
pub const FetchPattern = struct {
    /// The pattern as configured.
    text: []const u8,
    /// Private: the pattern compiled.
    matcher: glob_mod.Glob,

    /// `text`, which is borrowed, compiled in `a`, which holds the result.
    /// `case_fold` is `core.ignoreCase`.
    pub const CompileOptions = struct { case_fold: bool = false };

    pub fn compile(a: Allocator, text: []const u8, options: CompileOptions) Allocator.Error!FetchPattern {
        var glob: std.ArrayList(u8) = try .initCapacity(a, text.len);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c != '\\') {
                glob.appendAssumeCapacity(c);
            } else if (i + 1 < text.len and std.mem.findScalar(u8, "\\[]*?#", text[i + 1]) != null) {
                glob.appendSliceAssumeCapacity(text[i .. i + 2]);
                i += 1;
            } else glob.appendAssumeCapacity('/');
        }
        var pattern = glob.items;
        while (pattern.len > 1 and pattern[pattern.len - 1] == '/') pattern = pattern[0 .. pattern.len - 1];
        if (pattern.len == 0) return .{ .text = text, .matcher = .never };
        const anchored = std.mem.findScalar(u8, pattern, '/') != null;
        if (pattern[0] == '/') pattern = pattern[1..];
        return .{ .text = text, .matcher = try .compile(a, pattern, .{ .case_fold = options.case_fold, .anywhere = !anchored }) };
    }

    /// Whether the pattern names `path` or a directory above it.
    pub fn matches(p: *const FetchPattern, path: []const u8) bool {
        return p.matcher.ancestor(path) != null;
    }
};

/// Every pattern of a comma-separated list, compiled in `a`.
fn compilePatterns(a: Allocator, value: []const u8, case_fold: bool) Allocator.Error![]const FetchPattern {
    const texts = try splitPatterns(a, value);
    const patterns = try a.alloc(FetchPattern, texts.len);
    for (texts, patterns) |text, *pattern| pattern.* = try .compile(a, text, .{ .case_fold = case_fold });
    return patterns;
}

/// Split a comma-separated pattern list as git-lfs does: each part trimmed,
/// empty parts dropped. The slices borrow `value`.
fn splitPatterns(a: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len != 0) try out.append(a, trimmed);
    }
    return out.toOwnedSlice(a);
}

/// One object a checkout found missing, for a fetcher to go and get.
pub const Wanted = struct {
    /// The path the pointer was checked out at.
    path: []const u8,
    pointer: Pointer,
};

/// Errors a fetcher may return. Any of them fails the checkout; an object a
/// fetcher could not get and said nothing about is left as a pointer.
pub const FetchError = error{LfsFetchFailed} || Allocator.Error || Io.Cancelable;

/// Where the network plugs in: a caller that can fetch objects hands one to
/// checkout, a merge or whatever else writes files, which calls it once with
/// every object it found missing and then looks in the store again. One that
/// cannot know them all beforehand, an archive or an applied patch, calls it
/// for each file it comes to. A fetcher puts what it gets with
/// `Store.install`, naming the pointer it expected. A node its owner
/// embeds, found again from the node by `@fieldParentPtr`.
pub const Fetcher = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        fetch: *const fn (fetcher: *Fetcher, io: Io, store: *const Store, settings: *const Settings, wanted: []const Wanted) FetchError!void,
    };

    /// Ask for `wanted`.
    pub fn fetch(f: *Fetcher, io: Io, store: *const Store, settings: *const Settings, wanted: []const Wanted) Self.FetchError!void {
        return f.vtable.fetch(f, io, store, settings, wanted);
    }
};

/// A repository's LFS: its store and its settings, from the configuration
/// and `.lfsconfig`.
pub const Lfs = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    store: Store,
    settings: Settings,
    /// An `lfs.extension.<name>` is configured. git-lfs would run it on
    /// every clean and name it in the pointer, so a clean here is refused.
    extensions: bool,

    /// Errors from loading.
    pub const LoadError = Allocator.Error || config_mod.PathError;

    /// How `load` behaves.
    pub const Options = struct {
        /// The repository's common directory, which the repository keeps
        /// and closes.
        common_dir: aegis.own.Unowned(Io.Dir),
        /// The repository's `core.sharedRepository`
        /// (`Repository.sharedPermissions`), which the store's directories
        /// and objects are made with.
        shared: fs.Shared,
        /// Leave every pointer as it is on checkout.
        skip_smudge: bool = false,
    };

    /// Read the settings: `lfs.storage` from the configuration, and
    /// `lfs.fetchinclude`, `lfs.fetchexclude` and `lfs.url` as git-lfs reads
    /// them, from the configuration or, where it does not set them, from
    /// `.lfsconfig` (`Settings.get`). git-lfs lets `.lfsconfig` set only a
    /// few keys and `lfs.storage` is not one of them. `settings` is read
    /// here only; `common_dir` is borrowed for as long as the result lives.
    pub fn load(gpa: Allocator, settings: *const settings_mod.Settings, options: Options) LoadError!Lfs {
        const config = settings.config;
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const a = arena_instance.allocator();

        // git-lfs's own setting, expanded as git-lfs expands it: no
        // `:(optional)`; an empty one, or a name with no value, is none.
        const storage = settings_mod.configValue(config, "lfs.storage") orelse "";
        const root = if (storage.len != 0) try config_mod.interpolatePath(a, storage, config.sources.home) else "lfs";
        // filepathfilter reads it through git-lfs's gitEnv.Bool.
        const case_fold = settings_mod.configBool(settings_mod.configValue(config, "core.ignorecase") orelse "", false);

        const include = try settings.get(a, "lfs.fetchinclude");
        const exclude = try settings.get(a, "lfs.fetchexclude");
        const url = try settings.get(a, "lfs.url");

        var extensions = false;
        for (config.entries.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.section, "lfs") and std.mem.startsWith(u8, entry.subsection, "extension.")) {
                extensions = true;
            }
        }

        const fetch_include: []const FetchPattern = if (include) |v| try compilePatterns(a, v, case_fold) else &.{};
        const fetch_exclude: []const FetchPattern = if (exclude) |v| try compilePatterns(a, v, case_fold) else &.{};

        // The arena's state is taken after its last allocation: a copy taken
        // earlier would not hold the blocks allocated after it.
        return .{
            .gpa = gpa,
            .arena = arena_instance.state,
            .extensions = extensions,
            .store = .{ .base = options.common_dir, .root = root, .shared = options.shared },
            .settings = .{
                .fetch_include = fetch_include,
                .fetch_exclude = fetch_exclude,
                .skip_smudge = options.skip_smudge,
                .url = url,
            },
        };
    }

    /// Release the settings. The common directory is the caller's.
    pub fn deinit(l: *Lfs) void {
        var arena = l.arena.promote(l.gpa);
        arena.deinit();
        l.* = undefined;
    }
};

const testing = std.testing;

fn pointerText(comptime oid: []const u8, comptime size: []const u8) []const u8 {
    return "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize " ++ size ++ "\n";
}

const hello_oid = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03";

test "settings that outgrow the arena's first block are all freed with it" {
    // Enough patterns that their lists take blocks of their own, which the
    // arena's state did not hold when it was taken before them.
    const gpa = std.testing.allocator;
    const many = repeat("p,", 3000) ++ "p";
    var config = try config_mod.Config.parseText(gpa, "[lfs]\n" ++
        "\tfetchinclude = " ++ many ++ "\n" ++
        "\tfetchexclude = " ++ many ++ "\n", .local);
    defer config.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lfs = try Lfs.load(gpa, &.{ .gpa = gpa, .config = &config }, .{ .common_dir = .of(tmp.dir), .shared = .umask });
    defer lfs.deinit();
    try std.testing.expectEqual(@as(usize, 3001), lfs.settings.fetch_include.len);
    try std.testing.expectEqual(@as(usize, 3001), lfs.settings.fetch_exclude.len);
}

test "a pointer decodes and encodes to the same bytes" {
    const text = pointerText(hello_oid, "6");
    const p = Pointer.recognize(text) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(hello_oid, &p.oid);
    try testing.expectEqual(@as(u64, 6), p.size);
    var buf: [Pointer.max_encoded_len]u8 = undefined;
    try testing.expectEqualStrings(text, try p.encodeBuf(&buf));
}

test "what git-lfs reads as a pointer is one here, spelled any way it accepts" {
    const oid = hello_oid;
    // Carriage returns, blank lines, white space around the whole, a sign
    // on the size, and an older version.
    const accepted = [_][]const u8{
        "version https://git-lfs.github.com/spec/v1\r\noid sha256:" ++ oid ++ "\r\nsize 6\r\n",
        "\n\n  version https://git-lfs.github.com/spec/v1\n\noid sha256:" ++ oid ++ "\nsize 6",
        "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize +6\n",
        "version https://hawser.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize 6\n",
        comptime pointerText(oid, "6") ++ "\u{a0}\u{3000}",
    };
    for (accepted) |text| {
        const p = Pointer.recognize(text) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(oid, &p.oid);
        try testing.expectEqual(@as(u64, 6), p.size);
    }
}

test "what git-lfs does not read as a pointer is content, and the reason is named" {
    const oid = hello_oid;
    const refused = [_]struct { []const u8, std.meta.Tag(Pointer.Decoded) }{
        .{ "hello\n", .not_a_pointer },
        .{ "version https://git-lfs.github.com/spec/v2\noid sha256:" ++ oid ++ "\nsize 6\n", .bad_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid[0..63] ++ "\nsize 6\n", .bad_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize -1\n", .bad_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\noid md5:" ++ oid ++ "\nsize 6\n", .bad_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\nsize 6\noid sha256:" ++ oid ++ "\n", .bad_pointer },
        .{ comptime pointerText(oid, "6") ++ "extra line\n", .not_a_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize 6 7\n", .bad_pointer },
        .{ "git-lfs\n", .not_a_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\next-0-foo sha256:" ++ oid[0..63] ++ "\noid sha256:" ++ oid ++ "\nsize 6\n", .bad_pointer },
        // Past 64 bits, whichever of the multiplication and the addition
        // overflows: wrapped, these would read as sizes 4 and 0.
        .{ "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize 18446744073709551620\n", .bad_pointer },
        .{ "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ oid ++ "\nsize 18446744073709551616\n", .bad_pointer },
    };
    for (refused) |case| try testing.expectEqual(case[1], std.meta.activeTag(Pointer.decode(case[0])));
}

test "empty content is the pointer of an empty file, which encodes as nothing" {
    const p = Pointer.recognize("") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 0), p.size);
    try testing.expectEqualStrings(&empty_oid, &p.oid);
    var buf: [Pointer.max_encoded_len]u8 = undefined;
    try testing.expectEqualStrings("", try p.encodeBuf(&buf));
}

test "extensions are read in any order before the size and written by priority" {
    const oid = hello_oid;
    const other = "0000000000000000000000000000000000000000000000000000000000000001";
    const text = "version https://git-lfs.github.com/spec/v1\n" ++
        "ext-1-bar sha256:" ++ other ++ "\n" ++
        "ext-0-foo sha256:" ++ other ++ "\n" ++
        "oid sha256:" ++ oid ++ "\nsize 6\n";
    const p = Pointer.recognize(text) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), p.exts().len);
    try testing.expectEqualStrings("foo", p.exts()[0].name);
    try testing.expectEqualStrings("bar", p.exts()[1].name);
    var buf: [Pointer.max_encoded_len]u8 = undefined;
    try testing.expectEqualStrings("version https://git-lfs.github.com/spec/v1\n" ++
        "ext-0-foo sha256:" ++ other ++ "\n" ++
        "ext-1-bar sha256:" ++ other ++ "\n" ++
        "oid sha256:" ++ oid ++ "\nsize 6\n", try p.encodeBuf(&buf));

    const twice = "version https://git-lfs.github.com/spec/v1\n" ++
        "ext-0-foo sha256:" ++ other ++ "\n" ++
        "ext-0-bar sha256:" ++ other ++ "\n" ++
        "oid sha256:" ++ oid ++ "\nsize 6\n";
    try testing.expectEqual(.bad_pointer, std.meta.activeTag(Pointer.decode(twice)));
}

test "only the first 1024 bytes are asked whether they are a pointer" {
    var long: [2048]u8 = @splat('\n');
    const text = pointerText(hello_oid, "6");
    @memcpy(long[0..text.len], text);
    try testing.expect(Pointer.recognize(&long) != null);
    long[1500] = 'x';
    try testing.expect(Pointer.recognize(&long) != null);
}

test "the store names an object by its SHA-256 and gives it back at the right size" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .base = .of(tmp.dir), .root = "lfs" };

    var source: Io.Reader = .fixed("hello\n");
    const p = try store.install(io, &source, null);
    try testing.expectEqualStrings(hello_oid, &p.oid);
    try testing.expectEqual(@as(u64, 6), p.size);
    const stored = try tmp.dir.readFileAlloc(io, "lfs/objects/58/91/" ++ hello_oid, testing.allocator, .limited(64));
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings("hello\n", stored);
    try testing.expect(try store.contains(io, &p));

    // The same object again is kept, and a wrong expectation installs
    // nothing.
    var again: Io.Reader = .fixed("hello\n");
    _ = try store.install(io, &again, &p);
    var wrong: Io.Reader = .fixed("hellO\n");
    try testing.expectError(error.LfsObjectMismatch, store.install(io, &wrong, &p));
    var tmp_listing = try tmp.dir.openDir(io, "lfs/tmp", .{ .iterate = true });
    defer tmp_listing.close(io);
    var it = tmp_listing.iterate();
    try testing.expect(try it.next(io) == null);

    // A pointer whose size disagrees with the stored object is not that
    // object.
    var short = p;
    short.size = 5;
    try testing.expect(!try store.contains(io, &short));
}

/// Whether `text`, read as one fetch pattern, names `path`.
fn fetchPatternMatches(text: []const u8, path: []const u8, case_fold: bool) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pattern: FetchPattern = try .compile(arena.allocator(), text, .{ .case_fold = case_fold });
    return pattern.matches(path);
}

test "fetch patterns name a path, a directory above it, or a component anywhere" {
    try testing.expect(try fetchPatternMatches("images", "images/a.png", false));
    try testing.expect(try fetchPatternMatches("images", "assets/images/a.png", false));
    try testing.expect(try fetchPatternMatches("images/", "assets/images/a.png", false));
    try testing.expect(!try fetchPatternMatches("/images", "assets/images/a.png", false));
    try testing.expect(try fetchPatternMatches("/images", "images/a.png", false));
    try testing.expect(try fetchPatternMatches("*.psd", "art/deep/x.psd", false));
    try testing.expect(!try fetchPatternMatches("*.psd", "art/deep/x.png", false));
    try testing.expect(try fetchPatternMatches("art/deep", "art/deep/x.png", false));
    try testing.expect(!try fetchPatternMatches("deep/x.png", "art/deep/x.png", false));
    try testing.expect(try fetchPatternMatches("art/**/x.png", "art/a/b/x.png", false));
    try testing.expect(try fetchPatternMatches("art\\deep", "art/deep/x.png", false));
    try testing.expect(try fetchPatternMatches("IMAGES", "images/a.png", true));
    try testing.expect(!try fetchPatternMatches("/", "a.png", false));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const settings: Settings = .{
        .fetch_include = &.{try .compile(a, "images", .{ .case_fold = false })},
        .fetch_exclude = &.{try .compile(a, "*.psd", .{ .case_fold = false })},
    };
    try testing.expect(settings.fetchAllowed("images/a.png"));
    try testing.expect(!settings.fetchAllowed("images/a.psd"));
    try testing.expect(!settings.fetchAllowed("docs/a.png"));
}

test "a fetch pattern longer than a kilobyte names what it names" {
    // git-lfs reads a pattern of any length; one past the buffer the old
    // matcher copied it into named nothing at all.
    const long = repeat("d", 1500);
    try testing.expect(try fetchPatternMatches(long, "art/" ++ long ++ "/x.bin", false));
    try testing.expect(try fetchPatternMatches("/" ++ long, long ++ "/x.bin", false));
    try testing.expect(!try fetchPatternMatches(long, "art/" ++ long ++ "e/x.bin", false));
}

test "settings come from the configuration first and .lfsconfig second" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var config = try config_mod.Config.parseText(gpa, "[lfs]\n\tfetchexclude = y,z\n\tstorage = /elsewhere/lfs\n", .local);
    defer config.deinit();
    var settings: settings_mod.Settings = try .parse(gpa, &config, "[lfs]\n\tfetchinclude = a, b/c ,\n\tfetchexclude = x\n\tstorage = ignored\n\turl = https://lfs.example/\n");
    defer settings.deinit();
    var l = try Lfs.load(gpa, &settings, .{ .common_dir = .of(tmp.dir), .shared = .umask });
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.settings.fetch_include.len);
    try testing.expectEqualStrings("b/c", l.settings.fetch_include[1].text);
    try testing.expectEqual(@as(usize, 2), l.settings.fetch_exclude.len);
    try testing.expectEqualStrings("y", l.settings.fetch_exclude[0].text);
    try testing.expectEqualStrings("/elsewhere/lfs", l.store.root);
    try testing.expectEqualStrings("https://lfs.example/", l.settings.url.?);
}

test "a setting written with no value is not there, as git-lfs reads it: .lfsconfig's is taken" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var config = try config_mod.Config.parseText(gpa, "[lfs]\n\turl\n\tfetchinclude = a\n\tfetchinclude\n", .local);
    defer config.deinit();
    var settings: settings_mod.Settings = try .parse(gpa, &config, "[lfs]\n\turl = https://lfs.example/\n");
    defer settings.deinit();
    var l = try Lfs.load(gpa, &settings, .{ .common_dir = .of(tmp.dir), .shared = .umask });
    defer l.deinit();
    try testing.expectEqualStrings("https://lfs.example/", l.settings.url.?);
    try testing.expectEqual(@as(usize, 1), l.settings.fetch_include.len);
    try testing.expectEqualStrings("a", l.settings.fetch_include[0].text);
}

test "an empty lfs.storage, or one with no value, is git-lfs's default" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "[lfs]\n\tstorage =\n", "[lfs]\n\tstorage\n", "[lfs]\n\tstorage = /elsewhere\n\tstorage =\n" }) |text| {
        var config = try config_mod.Config.parseText(gpa, text, .local);
        defer config.deinit();
        var l = try Lfs.load(gpa, &.{ .gpa = gpa, .config = &config }, .{ .common_dir = .of(tmp.dir), .shared = .umask });
        defer l.deinit();
        try testing.expectEqualStrings("lfs", l.store.root);
    }
}

test "fuzz: any bytes are a pointer or a named reason, and a pointer survives its encoding" {
    try shakedown.check(testing.allocator, {}, fuzzPointer, .{});
}

fn fuzzPointer(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [1400]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    // Bytes refused are refused for one of the named reasons, and are no
    // pointer to encode.
    const p = switch (Pointer.decode(scratch[0..n])) {
        .pointer => |found| found,
        .not_a_pointer, .bad_pointer => return,
    };
    var buf: [Pointer.max_encoded_len]u8 = undefined;
    const encoded = try p.encodeBuf(&buf);
    // A pointer to nothing is the empty file whatever else it said.
    if (p.size == 0) return testing.expectEqualStrings("", encoded);
    // The oldest version string is shorter than the one written, so a
    // pointer at the limit can encode past it.
    if (encoded.len >= pointer_size_cutoff) return;
    const again = Pointer.recognize(encoded) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(&p.oid, &again.oid);
    try testing.expectEqual(p.size, again.size);
    try testing.expectEqual(p.extension_count, again.extension_count);
}

/// All errors reported by this namespace.
pub const Error = Store.ObjectPathError || Store.OpenError || Store.InstallError || FetchError || Lfs.LoadError || Io.Writer.Error || Io.Reader.ShortError || Allocator.Error || Self.FetchError;
