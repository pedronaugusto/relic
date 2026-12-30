//! The Git LFS server a remote has, and how it is reached: where its API is,
//! who the person is to it, and the HTTP requests that carry both.
//!
//! Where the API is follows git-lfs's own search, because a repository set up
//! for git-lfs has to find the same server here: `lfs.pushurl` for an upload,
//! then `lfs.url`, then the remote's `lfspushurl` and `lfsurl`, then the
//! remote's own URL with `.git/info/lfs` added — `/info/lfs` when it already
//! ends in `.git`. Every URL is rewritten by `url.<base>.insteadOf` first.
//! `.lfsconfig` at the top of the working tree may set a few of these where
//! the configuration does not, the same few git-lfs lets it set, because the
//! file arrives with the repository and is not the person's. A remote reached
//! over ssh has its API at `https://<host><path>` unless the server says
//! otherwise: `ssh <host> git-lfs-authenticate <path> <operation>`, run with
//! the person's own ssh through `program.zig`, answers with the URL to use and
//! a header that authenticates to it. Before that, as git-lfs does unless
//! `lfs.<url>.sshtransfer` says `never`, `ssh <host> git-lfs-transfer <path>
//! <operation>` is tried, and a server that speaks it moves the objects and
//! the locks over ssh alone (`lfsssh.zig`). A repository on this machine has
//! no API at all; its objects are copied between the two stores.
//!
//! Who the person is follows git-lfs too. A request goes out without
//! credentials unless `lfs.<url>.access` says `basic`; a 401 turns basic on for
//! that URL, as git-lfs turns it on, and the request is made again with a
//! credential from the person's helpers through `credential.zig`. When the API
//! is on the host the remote itself is on, the credential asked for is the
//! remote's, so the one git already uses is the one found. A credential that
//! works is stored once and one that is refused is erased. What the server
//! taught — that a URL wants credentials, that it has no locking API — is kept
//! for the rest of the `Client`'s life and handed back in `learned`, under the
//! keys git-lfs writes, so a caller that wants git-lfs's habit of writing them
//! to the repository's configuration can: `Client.remember` does.
//!
//! The connection settings are git's where git-lfs reads them as git does,
//! and git-lfs's where it does not. The TLS ones — `http.sslVerify`,
//! `http.sslCAInfo`, `http.sslCAPath` and their environment variables —
//! come from `http_settings.zig` for each request's URL, as `smart_http`
//! takes them, and the connections are uplink's: TLS
//! inside a proxy's tunnel, a server left unchecked where the settings say
//! so. A client certificate is git-lfs's: `http.sslCert` and `http.sslKey`
//! for `https://<host>/`, both or neither, the key in PEM; a key that is
//! encrypted is opened with the passphrase the helpers give for
//! `protocol=cert` and the key's path, as git-lfs asks for it. The rest are
//! git-lfs's own:
//! `http.extraHeader` is the values of the one best-matching
//! `http.<url>.extraHeader` key, by git-lfs's URL match, where git gathers
//! every matching key's and lets an empty one clear the list, and an
//! `Authorization` there is the one a request goes with, no credential
//! asked for, unless the server gave the request its own; the proxy
//! follows git-lfs's order (`proxyFor`), which is not curl's, and a tunnel
//! is asked for in Go's words; the timeouts are `lfs.dialtimeout`,
//! `lfs.tlstimeout` and `lfs.activitytimeout`, as git-lfs applies them
//! (`timeoutsFor`), and as many connections are kept as transfers run at
//! once; and the user agent is git-lfs's, which `http.userAgent` does not
//! change. The
//! credential helpers are asked as git asks them (`credential.zig`), with
//! the server's `LFS-Authenticate` and `WWW-Authenticate` values as
//! `wwwauth[]` unless `credential.<url>.skipwwwauth` says not to, which is
//! git-lfs's; where git-lfs's own conversation differs — it announces its
//! capabilities to a helper's `store` and `erase` too, and writes the keys
//! in no fixed order — git's is kept. A request that fails for want of a
//! credential, or that the server forbids, is described in
//! `Options.auth_failure`.
//!
//! relic reads no clock of its own. An action or a token the server says will
//! expire is not checked against one; a request refused because one has is
//! retried with a fresh batch, which is how git-lfs retries every failed
//! transfer anyway. Certificates to trust from `http.sslCAInfo` are checked
//! against the time when they are loaded, as `smart_http` checks them.

const ErrorNamespace = @This();
const core = @import("relic_core");
const refs_mod = core.refs;
const config_mod = core.config;
const Self = @This();

const std = @import("std");
const decimal = core.text.decimal;
const gitdate = core.text.date;
const percent = core.text.percent;
const quote = core.text.quote;
const warp = @import("warp");
test "a URL's host is looked up in .netrc as git-lfs's getNetrcHostname takes it" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "h", "h" },
        .{ "h:8080", "h" },
        .{ "h:", "h" },
        .{ "[::1]:80", "::1" },
        .{ "[::1]", null },
        .{ "a:b:c", null },
        .{ "[::1]x:80", null },
        .{ "h]:80", null },
        .{ "[a[b]:80", null },
    };
    for (cases) |case| {
        const got = netrcHost(case[0]);
        if (case[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}

test "a server's JSON is read as git-lfs reads it, within limits" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Unknown members ignored, a member given twice read into what the
    // first left, a header name given twice its last value, as a Go map
    // holds it.
    const auth = try parseAuthenticate(arena, .init("{\"href\":\"a\",\"extra\":[1,{}],\"href\":\"b\",\"header\":{\"X\":\"1\",\"Y\":\"2\",\"X\":\"3\"},\"HEADER\":{\"Z\":\"4\"}}"));
    try std.testing.expectEqualStrings("b", auth.href.?);
    try std.testing.expectEqual(@as(usize, 3), auth.headers.len);
    for (auth.headers) |h| {
        const want: []const u8 = if (std.mem.eql(u8, h.name, "X")) "3" else if (std.mem.eql(u8, h.name, "Y")) "2" else "4";
        try std.testing.expectEqualStrings(want, h.value);
    }
    // A hostile nesting is refused, not followed.
    var nested: std.ArrayList(u8) = .empty;
    try nested.appendSlice(arena, "{\"extra\":");
    for (0..1000) |_| try nested.append(arena, '[');
    for (0..1000) |_| try nested.append(arena, ']');
    try nested.append(arena, '}');
    try std.testing.expectError(error.MalformedResponse, parseAuthenticate(arena, .init(nested.items)));
}

test "LFS with no network is HttpUnavailable, before anything is dialed" {
    const gpa = testing.allocator;
    const io = testing.io;
    const t = try testSettings("", null);
    defer freeSettings(t);
    var client = try Client.open(gpa, io, &t.settings, .{ .remote = "origin", .where = .{}, .reach = .{ .means = .none } });
    defer client.deinit(io);
    try testing.expectError(error.HttpUnavailable, client.send(io, .{ .method = .GET, .url = "http://127.0.0.1:1/object" }));
    var reaching = try Client.open(gpa, io, &t.settings, .{ .remote = "origin", .where = .{}, .reach = .{ .means = .{ .programs = null, .network = &test_network } } });
    defer reaching.deinit(io);
    try testing.expectError(error.ConnectionFailed, reaching.send(io, .{ .method = .GET, .url = "http://127.0.0.1:1/object" }));
}

test "LFS checks certificates with the request Io before dialing" {
    const gpa = testing.allocator;
    const faults = try shakedown.FaultIo.init(gpa, testing.io, .{});
    defer faults.deinit();
    const io = faults.io();
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    const base = try dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const escaped = try config_mod.escapeValue(gpa, base);
    defer gpa.free(escaped);
    const text = try gpa.print("[http]\nsslCert = {0s}/missing.cert\nsslKey = {0s}/missing.key\n", .{escaped});
    defer gpa.free(text);
    const t = try testSettings(text, null);
    defer freeSettings(t);
    var client = try Client.open(gpa, testing.io, &t.settings, .{ .remote = "origin", .where = .{}, .reach = .{ .means = .{ .programs = null, .network = &test_network } } });
    defer client.deinit(io);
    const before = faults.count(.dirOpenFile);
    try testing.expectError(error.SslClientCertificateUnreadable, client.send(io, .{ .method = .GET, .url = "http://127.0.0.1:1/object" }));
    try testing.expect(faults.count(.dirOpenFile) > before);
    try testing.expectEqual(@as(u64, 0), faults.count(.netConnectIp));
}
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

const program = core.process.program;
const credential = core.wire.credential;
const auth_mod = core.wire.auth;
const http_settings = core.wire.http_settings;
const url_mod = core.wire.url;
const remote_mod = core.wire.remote;
const repo_mod = core.repo;
const odb_mod = core.odb;
const lfs = @import("lfs.zig");
const lfs_input = @import("input.zig");
const settings_mod = @import("settings.zig");
const Settings = settings_mod.Settings;
const UrlParts = settings_mod.UrlParts;
const mime_sniff = @import("mime_sniff.zig");
const fs = core.fs.engine;
const aegis = @import("aegis");
/// What a server, a client, a program or a cache file holds, read only by
/// a parser.
pub const Unparsed = aegis.input.Untrusted([]const u8);
const object = core.object;
const netrc_mod = @import("netrc.zig");
const time_text = @import("time_text.zig");
const lfsssh = @import("ssh.zig");
const client_cert = core.wire.client_cert;
const authorities = core.wire.authorities;
const uplink = @import("uplink");
const cloak = @import("cloak");
const strand = @import("strand");
const shakedown = @import("shakedown");
const Means = core.transport.Means;

const Config = config_mod.Config;

/// What a request is for. The API has one endpoint for each, and git-lfs's
/// `lfs.pushurl` and `lfspushurl` apply to `upload` alone.
pub const Operation = enum {
    download,
    upload,
};

/// What the client calls itself. A server that treats git-lfs specially looks
/// for the `git-lfs/` in front.
pub const user_agent = "git-lfs/3 (relic)";

/// The widest zstd window a download is decoded with: git-lfs's decoder's
/// own limit, 512 MiB.
pub const zstd_window_max: u64 = 512 << 20;

/// The media type of the API's requests and answers.
pub const media_type = "application/vnd.git-lfs+json";

/// Errors from finding a server and talking to it.
pub const Error = error{
    /// There is no URL to find the server from: no `lfs.url`, no remote of
    /// that name with a URL, and the name is not a URL itself.
    LfsEndpointUnknown,
    /// `lfs.<url>.sshtransfer` is neither `negotiate` nor `never` — git-lfs
    /// takes `always` to mean the pure-ssh protocol and nothing else — and
    /// the pure-ssh protocol did not start. `Client.message` holds what ssh
    /// said.
    LfsAuthenticateDisabled,
    /// `git-lfs-authenticate` over ssh failed, after git-lfs's retries.
    /// `Client.message` holds what it said.
    LfsAuthenticateFailed,
    /// `lfs.<url>.access` asks for, or the server offers only, an
    /// authentication scheme other than basic: `negotiate` or `ntlm`.
    LfsAccessUnsupported,
    /// The server refused every credential. `Client.message` holds its
    /// reason.
    AuthenticationFailed,
    /// An answer that is not what the API sends: JSON that does not parse,
    /// a hash algorithm other than SHA-256, a content type that is not the
    /// API's.
    MalformedResponse,
    /// A status the operation cannot go past. `Client.message` holds it and
    /// the server's reason.
    HttpStatus,
    /// The server's own URL does not parse, or names no host.
    MalformedUrl,
    /// A redirect from `https` to `http`, which git-lfs refuses too.
    InsecureRedirect,
    /// More than three redirects of one request.
    TooManyRedirects,
    /// The connection failed, or broke. `Client.message` holds why.
    ConnectionFailed,
    /// The server asked for a client certificate and refused the one it
    /// was sent, or wanted one and was sent none. `Client.message` names
    /// its TLS alert.
    ClientCertificateRejected,
    /// The server asked for a client certificate in signature schemes the
    /// key does not sign with.
    ClientCertificateSchemeUnsupported,
    /// `http.sslCAInfo` or `http.sslCAPath` names a file or directory that
    /// could not be read as certificates.
    SslCertificateUnreadable,
    /// An `http.*` value that does not parse.
    InvalidHttpSetting,
    /// A header from the configuration or from the server holds a line
    /// break, or has no name.
    InvalidHttpHeader,
    /// A proxy that does not parse, or whose scheme is unsupported.
    InvalidProxy,
    /// ssh is a program, and the caller handed in no `program.Programs`.
    ProgramsNotGranted,
    /// A configuration value that does not unquote.
    MalformedValue,
    /// An answer larger than the operation reads.
    StreamTooLong,
    /// A zstd body whose frame asks for a window wider than
    /// `zstd_window_max`, which git-lfs's decoder refuses too.
    LfsZstdWindowTooLarge,
    /// A proxy refused the tunnel. `Client.message` holds its status, or
    /// its SOCKS reply code.
    ProxyRefused,
    /// A proxy wants credentials it was not given, or refused the ones it
    /// was.
    ProxyAuthenticationRequired,
    /// A proxy asks to be answered only in schemes relic does not speak:
    /// Negotiate, NTLM.
    ProxyAuthMethodUnsupported,
    /// A SOCKS proxy could not reach the server, or a name it was to look
    /// up.
    ProxyHostUnreachable,
    /// A SOCKS4 proxy, which carries no IPv6 address, and a server that has
    /// only one.
    ProxyAddressUnsupported,
    /// A proxy's answer that is neither SOCKS nor HTTP.
    ProxyProtocolError,
    /// relic was built without HTTP, and with it Git LFS: its `http` build
    /// option is off.
    HttpUnavailable,
} || credential.Error || lfsssh.Error || client_cert.Error || Allocator.Error || Io.Cancelable;

//=====================================================================
// Where the API is
//=====================================================================

/// Where a remote's LFS API is.
pub const Endpoint = struct {
    /// The API's URL: `https://host/repo.git/info/lfs` and the like, or a
    /// `file://` URL naming a repository on this machine, which has no API.
    url: []const u8,
    /// How `git-lfs-authenticate` is reached, for a remote reached over
    /// ssh.
    ssh: ?Ssh = null,
    /// The URL the endpoint was found from, before `.git/info/lfs` was
    /// added: what `lfs.<url>.sshtransfer` is matched against.
    original: []const u8,
    /// The path a repository on this machine is opened by, as the disk spells
    /// it: a plain path as it was given, or what a `file://` URL names, read
    /// as the transport reads one (`transport.url.Identity`), its escapes
    /// decoded and its host left out. `null` for every other endpoint.
    local_path: ?[]const u8 = null,

    /// An ssh remote's host and path.
    pub const Ssh = struct {
        /// `user@host`, or `host`.
        user_and_host: []const u8,
        port: ?[]const u8 = null,
        /// What `git-lfs-authenticate` is given.
        path: []const u8,
    };

    /// Whether the endpoint is a repository on this machine.
    pub fn isLocal(e: Endpoint) bool {
        return e.local_path != null;
    }
};

/// What finding an endpoint may need besides the settings.
pub const Where = struct {
    /// The absolute path a relative local path is taken against: the
    /// working tree, or the repository of a bare one.
    base: ?[]const u8 = null,
    /// The repository's `FETCH_HEAD`, whose first line names the URL last
    /// fetched from: git-lfs's last resort for `origin`.
    fetch_head: ?[]const u8 = null,
};

/// Find the endpoint of `remote` — a remote's name or a URL — for
/// `operation`, as git-lfs finds it. Everything is allocated in `arena`.
pub fn findEndpoint(
    arena: Allocator,
    settings: *const Settings,
    remote: []const u8,
    operation: Operation,
    where: Where,
) Self.Error!Endpoint {
    if (operation == .upload) {
        if (try settings.get(arena, "lfs.pushurl")) |u| return newEndpoint(arena, settings, operation, u, where.base);
    }
    if (try settings.get(arena, "lfs.url")) |u| return newEndpoint(arena, settings, operation, u, where.base);
    if (!std.mem.eql(u8, remote, "origin")) {
        if (try remoteEndpoint(arena, settings, remote, operation, where.base)) |e| return e;
    }
    if (try remoteEndpoint(arena, settings, "origin", operation, where.base)) |e| return e;
    // Nothing configured: the URL `FETCH_HEAD` says was last fetched from,
    // as a download endpoint whatever the operation, which is what
    // git-lfs does.
    if (where.fetch_head) |text| {
        if (fetchHeadUrl(text)) |u| return endpointFromCloneUrl(arena, settings, .download, u, where.base);
    }
    return error.LfsEndpointUnknown;
}

/// The URL on the first line of `FETCH_HEAD`, as git-lfs's pattern reads it:
/// an object name, an optional `not-for-merge`, and `'<ref>' of <url>` after
/// an optional `branch ` or `tag `; a URL of letters, digits and `/.-:_`.
pub fn fetchHeadUrl(text: []const u8) ?[]const u8 {
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    var fields = std.mem.splitScalar(u8, line, '\t');
    const oid = fields.next() orelse return null;
    if (oid.len < 40 or oid.len > 64) return null;
    for (oid) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    const merge = fields.next() orelse return null;
    if (merge.len != 0 and !std.mem.eql(u8, merge, "not-for-merge")) return null;
    var rest = fields.rest();
    if (std.mem.startsWith(u8, rest, "branch ")) rest = rest["branch ".len..] else if (std.mem.startsWith(u8, rest, "tag ")) rest = rest["tag ".len..];
    if (rest.len == 0 or rest[0] != '\'') return null;
    const at = std.mem.findLast(u8, rest, "' of ") orelse return null;
    const url = std.mem.trim(u8, rest[at + "' of ".len ..], " \t\r");
    if (url.len == 0) return null;
    for (url) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "/.-:_", c) == null) return null;
    }
    return url;
}

/// The remote git-lfs uses when none is named: for a download the branch's
/// `remote`, else `remote.lfsdefault`, else the only remote there is, else
/// `origin`; for an upload the branch's `pushRemote`, else
/// `remote.lfspushdefault`, else `remote.pushDefault`, else the download's.
/// `branch` is the branch `HEAD` is on, without `refs/heads/`.
pub fn defaultRemote(arena: Allocator, settings: *const Settings, branch: ?[]const u8, operation: Operation) Self.Error![]const u8 {
    if (operation == .upload) {
        if (branch) |b| {
            if (try settings.get(arena, try arena.print("branch.{s}.pushremote", .{b}))) |r| return r;
        }
        if (try settings.get(arena, "remote.lfspushdefault")) |r| return r;
        if (try settings.get(arena, "remote.pushdefault")) |r| return r;
    }
    if (branch) |b| {
        if (try settings.get(arena, try arena.print("branch.{s}.remote", .{b}))) |r| return r;
    }
    if (try settings.get(arena, "remote.lfsdefault")) |r| return r;
    const names = try remote_mod.names(arena, settings.config);
    if (names.len == 1) return names[0];
    return "origin";
}

fn remoteEndpoint(arena: Allocator, settings: *const Settings, remote: []const u8, operation: Operation, base: ?[]const u8) Error!?Endpoint {
    if (operation == .upload) {
        const key = try arena.print("remote.{s}.lfspushurl", .{remote});
        if (try settings.get(arena, key)) |u| {
            const endpoint = try newEndpoint(arena, settings, operation, u, base);
            return endpoint;
        }
    }
    const key = try arena.print("remote.{s}.lfsurl", .{remote});
    if (try settings.get(arena, key)) |u| {
        const endpoint = try newEndpoint(arena, settings, operation, u, base);
        return endpoint;
    }
    const git_url = (try gitRemoteUrl(arena, settings, remote, .{ .for_push = operation == .upload })) orelse return null;
    const endpoint = try endpointFromCloneUrl(arena, settings, operation, git_url, base);
    return endpoint;
}

/// The remote's own URL, as git-lfs asks for it: `pushurl` for a push, else
/// `url`, else the name itself when it is a URL.
pub const RemoteUrlOptions = struct { for_push: bool = false };

pub fn gitRemoteUrl(arena: Allocator, settings: *const Settings, remote: []const u8, options: RemoteUrlOptions) Self.Error!?[]const u8 {
    if (options.for_push) {
        const key = try arena.print("remote.{s}.pushurl", .{remote});
        if (try settings.get(arena, key)) |u| return u;
    }
    const key = try arena.print("remote.{s}.url", .{remote});
    if (try settings.get(arena, key)) |u| return u;
    // A name with a scheme, or with a colon as the scp-like form has one,
    // is a URL git-lfs takes as given.
    if (std.mem.find(u8, remote, "://") != null) return remote;
    if (std.mem.findScalar(u8, remote, ':') != null) return remote;
    if (std.mem.findScalar(u8, remote, '/') != null) return remote;
    return null;
}

/// git-lfs's `NewEndpointFromCloneURL`: the endpoint, with `.git/info/lfs`
/// — or `/info/lfs` after a `.git` — added to anything but a local path.
fn endpointFromCloneUrl(arena: Allocator, settings: *const Settings, operation: Operation, raw: []const u8, base: ?[]const u8) Error!Endpoint {
    var e = try newEndpoint(arena, settings, operation, raw, base);
    var u = e.url;
    if (std.mem.endsWith(u8, u, "/")) u = u[0 .. u.len - 1];
    if (e.isLocal()) {
        e.url = u;
        return e;
    }
    const last_slash = std.mem.findScalarLast(u8, u, '/') orelse 0;
    const ext_start = std.mem.findScalarLast(u8, u, '.');
    const ends_git = if (ext_start) |dot| dot > last_slash and std.mem.eql(u8, u[dot..], ".git") else false;
    e.url = try arena.print("{s}{s}", .{ u, if (ends_git) "/info/lfs" else ".git/info/lfs" });
    return e;
}

/// git-lfs's `NewEndpoint`: a URL, rewritten by `insteadOf`, read by its
/// scheme.
fn newEndpoint(arena: Allocator, settings: *const Settings, operation: Operation, raw_in: []const u8, base: ?[]const u8) Error!Endpoint {
    var raw = raw_in;
    if (operation == .upload) {
        if (try rewriteUrl(arena, settings, raw, .push)) |r| raw = r else if (try rewriteUrl(arena, settings, raw, .fetch)) |r| raw = r;
    } else if (try rewriteUrl(arena, settings, raw, .fetch)) |r| raw = r;

    if (raw.len == 0) return error.LfsEndpointUnknown;
    if (UrlParts.parse(raw)) |parts| {
        const scheme = parts.scheme;
        if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
            return .{ .url = raw, .original = raw };
        }
        if (std.ascii.eqlIgnoreCase(scheme, "file")) {
            // The transport knows a scheme by its exact name, as git does;
            // git-lfs takes one in any case.
            const u = try arena.print("file{s}", .{raw[scheme.len..]});
            const named = url_mod.Identity.parse(arena, u) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.LfsEndpointUnknown,
            };
            return .{ .url = u, .original = raw, .local_path = named.url.path };
        }
        if (std.ascii.eqlIgnoreCase(scheme, "ssh") or std.ascii.eqlIgnoreCase(scheme, "git+ssh") or
            std.ascii.eqlIgnoreCase(scheme, "ssh+git"))
        {
            return sshEndpoint(arena, raw, parts);
        }
        if (std.ascii.eqlIgnoreCase(scheme, "git")) {
            // `git://` has no API; git-lfs asks `lfs.gitprotocol`'s scheme
            // at the same host and path.
            const protocol = (try settings.get(arena, "lfs.gitprotocol")) orelse "https";
            const u = try arena.print("{s}{s}", .{ protocol, raw[scheme.len..] });
            return .{ .url = u, .original = u };
        }
        return error.LfsEndpointUnknown;
    }
    if (url_mod.isLocal(raw)) {
        const absolute = if (std.Io.Dir.path.isAbsolute(raw) or base == null)
            raw
        else
            try std.Io.Dir.path.resolveAlloc(arena, &.{ base.?, raw });
        const u = try localFileUrl(arena, absolute);
        return .{ .url = u, .original = u, .local_path = absolute };
    }
    // `[user@]host:path`, or `[host:port]:path`.
    const parsed = url_mod.Url.parse(raw) catch return error.LfsEndpointUnknown;
    if (parsed.scheme != .ssh) return error.LfsEndpointUnknown;
    const user_and_host = if (parsed.user) |user| try arena.print("{s}@{s}", .{ user, parsed.host }) else parsed.host;
    var port: ?[]const u8 = null;
    if (parsed.port) |p| port = try arena.print("{d}", .{p});
    const path = parsed.path;
    return .{
        .url = try arena.print("https://{s}/{s}", .{ parsed.host, path }),
        // As written, its slash too: `/srv/r.git` is not `srv/r.git`, which
        // the server's shell looks for in the login directory.
        .ssh = .{ .user_and_host = user_and_host, .port = port, .path = path },
        .original = raw,
    };
}

/// `url.<base>.insteadOf`, or `pushInsteadOf`, applied as git-lfs applies
/// it: the longest base wins.
fn rewriteUrl(arena: Allocator, settings: *const Settings, url: []const u8, which: remote_mod.Rewrite) Error!?[]const u8 {
    return remote_mod.rewrite(arena, settings.config, url, which) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedValue,
    };
}

/// An `ssh://` URL: the host and port for ssh, the path for
/// `git-lfs-authenticate`, and `https://<host><path>` for the API.
fn sshEndpoint(arena: Allocator, raw: []const u8, parts: UrlParts) Error!Endpoint {
    // git-lfs reads the host as `name[:digits]` and gives up on anything
    // else, an IPv6 literal included.
    if (parts.host.len == 0 or std.mem.findScalar(u8, parts.authority, '[') != null) return error.LfsEndpointUnknown;
    if (parts.port) |p| {
        for (p) |c| if (!std.ascii.isDigit(c)) return error.LfsEndpointUnknown;
    }
    const user_and_host = if (parts.user) |user|
        (if (user.len != 0) try arena.print("{s}@{s}", .{ user, parts.host }) else parts.host)
    else
        parts.host;
    const path = try percentDecode(arena, parts.path);
    return .{
        .url = try arena.print("https://{s}{s}", .{ parts.host, path }),
        .ssh = .{ .user_and_host = user_and_host, .port = parts.port, .path = path },
        .original = raw,
    };
}

/// `file://` and an absolute path, `/`-separated, as git-lfs writes one.
fn localFileUrl(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const slashed = try arena.dupe(u8, path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, slashed, '\\', '/');
    if (slashed.len != 0 and slashed[0] != '/') return arena.print("file:///{s}", .{slashed});
    return arena.print("file://{s}", .{slashed});
}

/// The host git-lfs looks a URL's `host[:port]` up in `.netrc` by: the
/// whole when it has no `:`, else the host Go's `net.SplitHostPort` takes
/// from it, brackets gone; `null` where that refuses it (`[::1]` with no
/// port, `a:b:c`), and git-lfs then uses no `.netrc`.
pub fn netrcHost(authority: []const u8) ?[]const u8 {
    const colon = std.mem.findScalarLast(u8, authority, ':') orelse return authority;
    var host: []const u8 = undefined;
    var after_open: usize = 0;
    var after_close: usize = 0;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        if (close + 1 != colon) return null;
        host = authority[1..close];
        after_open = 1;
        after_close = close + 1;
    } else {
        host = authority[0..colon];
        if (std.mem.findScalar(u8, host, ':') != null) return null;
    }
    if (std.mem.findScalar(u8, authority[after_open..], '[') != null) return null;
    if (std.mem.findScalar(u8, authority[after_close..], ']') != null) return null;
    return host;
}

fn percentDecode(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '%') == null) return text;
    return percent.decode(a, text, .decode);
}

//=====================================================================
// git-lfs-authenticate
//=====================================================================

/// What `git-lfs-authenticate` answered: where the API is, and a header
/// that authenticates to it.
pub const SshAuth = struct {
    href: ?[]const u8 = null,
    headers: []const http.Header = &.{},
    /// `expires_in` as git-lfs reads it, a `time.Duration` it then takes
    /// as seconds; else `lfs.defaulttokenttl` when the answer gives no
    /// expiry at all.
    expires_in: i64 = 0,
    /// `expires_at`; Go's zero time for none.
    expires_at: time_text.GoTime = .{},

    /// Whether the answer, given at `now`, expires within five seconds of
    /// it, as git-lfs's cache asks before it reuses one.
    pub fn expiredAt(a: SshAuth, now: Io.Timestamp) bool {
        return expiresWithin(now, a.expires_in, a.expires_at, 5);
    }
};

/// git-lfs's `IsExpiredAtOrIn` with the start and the check both at `now`:
/// `in` is seconds, taken to a `time.Duration` as Go multiplies, wrapping;
/// one that is not zero wins over `at`, and neither (`at` Go's zero time) is
/// no expiry.
pub fn expiresWithin(now_at: Io.Timestamp, in_s: i64, at: time_text.GoTime, margin_s: i64) bool {
    const margin = aegis.units.Duration(.second, i64).fromRaw(margin_s).convert(.nanosecond, i128, .exact);
    // Go's time.Duration: int64 nanoseconds, wrapping as Go wraps them,
    // which is the exact product cut to its low 64 bits.
    const in_go: aegis.units.Duration(.nanosecond, i64) = .fromRaw(@truncate(aegis.units.Duration(.second, i64).fromRaw(in_s).convert(.nanosecond, i128, .exact).raw()));
    // Go's nanoseconds, compared as git-lfs compares them
    if (!in_go.eql(.fromRaw(0))) return in_go.convert(.nanosecond, i128, .exact).compare(margin) == .lt;
    if (at.isZero()) return false;
    return at.instant().compare(time_text.GoTime.Instant.fromTimestamp(now_at, .exact).saturatingAdd(margin)) == .lt;
}

/// The program git-lfs runs to reach an ssh remote and the arguments it
/// hands it, for `git-lfs-authenticate <path> <operation>`. The program
/// comes from `GIT_SSH_COMMAND` or `core.sshCommand`, each a command line,
/// else `GIT_SSH`, else `ssh`; the port is `-p`, or `-P` to the PuTTY
/// family; a host beginning with `-` is fenced off with `--` for OpenSSH and
/// stripped of its dashes for anything else.
pub fn sshArguments(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    settings: *const Settings,
    ssh: Endpoint.Ssh,
    operation: Operation,
) Self.Error!program.Invocation {
    const remote = try remoteCommand(arena, "git-lfs-authenticate", ssh.path, operation);
    return sshInvocation(arena, environ, settings, .{ .ssh = ssh, .remote_command = remote }, .{ .multiplex = null });
}

/// `<program_name> <path> <operation>`, the command line an ssh server's
/// shell is handed. The path is one word of it whatever it holds: as git-lfs
/// writes it when it is made only of characters every shell reads as
/// themselves, and quoted as git's `sq_quote` quotes it otherwise: an empty
/// one too, and one that is not ASCII, whose bytes a shell reads by its
/// locale. A path that begins with `-` would be read as an option, and is
/// refused as git refuses it; one with a NUL is no argument at all.
fn remoteCommand(arena: Allocator, program_name: []const u8, path: []const u8, operation: Operation) (Allocator.Error || error{MalformedUrl})![]const u8 {
    if (std.mem.startsWith(u8, path, "-") or std.mem.findScalar(u8, path, 0) != null) return error.MalformedUrl;
    const plain = for (path) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '_', '-', '+', '~', '@', ':', ',', '%' => {},
        else => break false,
    } else path.len != 0;
    const word = if (plain) path else quoted: {
        var out: Io.Writer.Allocating = .init(arena);
        quote.sq(&out.writer, path) catch return error.OutOfMemory;
        break :quoted out.written();
    };
    return arena.print("{s} {s} {s}", .{ program_name, word, @tagName(operation) });
}

/// The ssh program git-lfs runs, and the option dialect it speaks.
pub const SshProgram = struct {
    command: []const u8,
    shell: bool,
    variant: enum { ssh, simple, putty, tortoise },
};

/// Which ssh git-lfs runs: `GIT_SSH_COMMAND`, else `GIT_SSH`, else
/// `core.sshCommand`, else `ssh`; its variant from `GIT_SSH_VARIANT` or
/// `ssh.variant`, else from the program's name.
pub fn sshProgram(arena: Allocator, environ: *const std.process.Environ.Map, settings: *const Settings) Self.Error!SshProgram {
    var command: []const u8 = "";
    var shell = false;
    if (environ.get("GIT_SSH_COMMAND")) |line| {
        if (firstField(line)) |_| {
            command = line;
            shell = true;
        }
    }
    if (command.len == 0) {
        if (environ.get("GIT_SSH")) |path| {
            if (path.len != 0) command = path;
        }
    }
    if (command.len == 0) {
        if (try settings.get(arena, "core.sshcommand")) |line| {
            if (firstField(line)) |_| {
                command = line;
                shell = true;
            }
        }
    }
    if (command.len == 0) command = "ssh";
    const program_name = if (shell) firstField(command).? else command;

    var out: SshProgram = .{ .command = command, .shell = shell, .variant = .ssh };
    var named: ?[]const u8 = environ.get("GIT_SSH_VARIANT");
    if (named == null) named = try settings.get(arena, "ssh.variant");
    var autodetect = true;
    if (named) |name| {
        if (std.mem.eql(u8, name, "auto")) {
            autodetect = true;
        } else {
            autodetect = false;
            out.variant = if (std.mem.eql(u8, name, "simple"))
                .simple
            else if (std.mem.eql(u8, name, "putty") or std.mem.eql(u8, name, "plink"))
                .putty
            else if (std.mem.eql(u8, name, "tortoiseplink"))
                .tortoise
            else
                .ssh;
        }
    }
    if (autodetect) {
        var base = program_name[if (std.mem.findLastAny(u8, program_name, "/\\")) |sep| sep + 1 else 0..];
        if (!std.mem.eql(u8, base, "ssh")) {
            if (std.mem.findScalarLast(u8, base, '.')) |dot| base = base[0..dot];
        }
        if (std.ascii.eqlIgnoreCase(base, "plink")) out.variant = .putty;
        if (std.ascii.eqlIgnoreCase(base, "tortoiseplink")) out.variant = .tortoise;
    }
    return out;
}

/// OpenSSH's connection sharing, as git-lfs asks for it: the first
/// connection the master, the rest sharing its socket.
pub const Multiplex = struct {
    master: bool,
    control_path: []const u8,
};

pub const SshInputs = struct { ssh: Endpoint.Ssh, remote_command: []const u8 };
pub const SshOptions = struct { multiplex: ?Multiplex = null };

/// The invocation of ssh that runs `inputs.remote_command` on the host, as
/// git-lfs starts it: the port is `-p`, or `-P` to the PuTTY family; a host
/// beginning with `-` is fenced off with `--` for OpenSSH and stripped of
/// its dashes for anything else; `multiplex` is asked of OpenSSH alone.
pub fn sshInvocation(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    settings: *const Settings,
    inputs: SshInputs,
    options: SshOptions,
) Self.Error!program.Invocation {
    const ssh = inputs.ssh;
    const remote_command = inputs.remote_command;
    const multiplex = options.multiplex;
    const prog = try sshProgram(arena, environ, settings);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, prog.command);
    if (prog.variant == .tortoise) try argv.append(arena, "-batch");
    if (multiplex) |m| {
        if (prog.variant == .ssh) {
            try argv.append(arena, if (m.master) "-oControlMaster=yes" else "-oControlMaster=no");
            try argv.append(arena, try arena.print("-oControlPath={s}", .{m.control_path}));
        }
    }
    if (ssh.port) |port| {
        try argv.append(arena, if (prog.variant == .putty or prog.variant == .tortoise) "-P" else "-p");
        try argv.append(arena, port);
    }
    if (ssh.user_and_host.len != 0 and ssh.user_and_host[0] == '-') {
        if (prog.variant == .ssh) {
            try argv.appendSlice(arena, &.{ "--", ssh.user_and_host });
        } else try argv.append(arena, std.mem.trimStart(u8, ssh.user_and_host, "-"));
    } else try argv.append(arena, ssh.user_and_host);
    try argv.append(arena, remote_command);
    return .{ .argv = argv.items, .shell = prog.shell, .stderr = .capture, .unset = &program.repository_variables };
}

/// The first word of a command line, quotes taken off, or `null` for one
/// that is all white space: git-lfs's `QuotedFields(...)[0]`.
fn firstField(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '\'' or trimmed[0] == '"') {
        if (std.mem.findScalarPos(u8, trimmed, 1, trimmed[0])) |close| return trimmed[1..close];
    }
    const end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
    return trimmed[0..end];
}

/// The messages that say the server has no `git-lfs-authenticate`, which
/// git-lfs takes as a reason to use the guessed endpoint rather than fail.
const authenticate_missing = [_][]const u8{
    "git-lfs-authenticate: not found",
    "git-lfs-authenticate: command not found",
    "git-lfs-authenticate: no such file",
    "command not found: git-lfs-authenticate",
};

/// How a JSON answer is read: as git-lfs's `lfshttp.DecodeJSON` reads an
/// HTTP body, the first value with whatever follows it left, or as
/// `json.Unmarshal` reads a program's answer, alone.
pub const JsonFrom = enum { http, program };

/// How git-lfs's Go reads JSON into a Go type (`encoding/json`): unknown
/// members passed over, a member given again merged into what the first
/// left, names matched exactly and then by case folding, `null` keeping a
/// value, integers only as written, and text that is not Unicode as U+FFFD.
const go_json = strand.json.Reading(.{ .duplicates = .merge, .nulls = .keep });
const go_options: go_json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .names = .fold_case,
    .integers = .digits,
    .invalid_unicode = .replace,
};

/// A JSON answer read into `T` as git-lfs's Go reads it into the matching Go
/// type: unknown members passed over, a member given again merged into what
/// the first left, names matched exactly and then by case folding, `null`
/// keeping a value. An HTTP body as `lfshttp.DecodeJSON` reads it, the first
/// value with whatever follows it left, or a program's answer as
/// `json.Unmarshal` reads it, alone. The text is copied into `arena`, which
/// the result's strings point into.
pub fn parseJson(comptime T: type, arena: Allocator, text: Unparsed, from: JsonFrom) (Allocator.Error || error{MalformedResponse})!T {
    const owned = try arena.dupe(u8, text.readForParse());
    const read = switch (from) {
        .http => if (go_json.parsePrefixLeaky(T, arena, owned, go_options)) |prefix| prefix.value else |err| err,
        .program => go_json.parseLeaky(T, arena, owned, go_options),
    };
    return read catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedResponse,
    };
}

/// Whether an HTTP answer's `Content-Type` is one git-lfs reads as JSON:
/// `application/vnd.git-lfs+json` or `application/json`, with parameters
/// after a `;` or none, as written (`lfshttp.DecodeJSON`).
pub fn isJsonType(content_type: []const u8) bool {
    inline for (.{ media_type, "application/json" }) |t| {
        if (std.mem.startsWith(u8, content_type, t) and (content_type.len == t.len or content_type[t.len] == ';')) return true;
    }
    return false;
}

/// A server's `header` object: names and values, in its order.
pub const HeaderMap = strand.core.Pairs([]const u8, []const u8);

/// The headers `map` names, checked, in `arena`. A name given twice is its
/// last value, as git-lfs reads the object.
pub fn headersOf(arena: Allocator, map: HeaderMap) (Allocator.Error || error{InvalidHttpHeader})![]const http.Header {
    const out = try arena.alloc(http.Header, map.items.len);
    for (map.items, out) |kv, *to| {
        try checkHeader(kv.key, kv.value);
        to.* = .{ .name = kv.key, .value = kv.value };
    }
    return out;
}

/// A server's reason for a refusal.
const Reason = struct {
    message: []const u8 = "",
};

/// `git-lfs-authenticate`'s answer, read.
pub fn parseAuthenticate(arena: Allocator, answer: Unparsed) Self.Error!SshAuth {
    const Answer = struct {
        href: []const u8 = "",
        header: HeaderMap = .{ .items = &.{} },
        expires_in: i64 = 0,
        expires_at: time_text.GoTime = .{},
    };
    const parsed = try parseJson(Answer, arena, answer, .program);
    return .{
        .href = if (parsed.href.len != 0) parsed.href else null,
        .headers = try headersOf(arena, parsed.header),
        .expires_in = parsed.expires_in,
        .expires_at = parsed.expires_at,
    };
}

/// Errors from `checkHeader`.
pub const CheckHeaderError = error{InvalidHttpHeader};

/// A header the standard library can be handed: a name with no colon and no
/// line break, a value with no line break.
pub fn checkHeader(name: []const u8, value: []const u8) CheckHeaderError!void {
    if (name.len == 0) return error.InvalidHttpHeader;
    if (std.mem.findAny(u8, name, ":\r\n") != null) return error.InvalidHttpHeader;
    if (std.mem.findAny(u8, value, "\r\n") != null) return error.InvalidHttpHeader;
}

//=====================================================================
// The client
//=====================================================================

/// How a client behaves.
pub const Options = struct {
    /// What the server is reached with. Its programs: ssh for an ssh
    /// remote, credential helpers and askpass for a server that wants a
    /// credential; their environment is where `GIT_SSH_COMMAND`, `GIT_SSH`
    /// and the proxy variables are read. Its network: every HTTP request,
    /// `error.HttpUnavailable` without one (`relic.transport.Means`).
    means: Means,
    /// What stands in for a terminal when a server asks for a credential no
    /// helper has.
    prompt: ?credential.Prompt = null,
    /// Filled in when a request fails for want of a credential, or is
    /// forbidden: see `auth.Failure`.
    auth_failure: ?*auth_mod.Failure = null,
    /// The time of the operation, in seconds since the epoch, which the
    /// library never reads for itself. With it, as git-lfs does with its
    /// clock: an action or a `git-lfs-authenticate` token that expires
    /// within five seconds of it is not used, a `Retry-After` given as a
    /// date is waited out, `lfs/tmp` is swept after a transfer, and a
    /// credential helper's password past its `password_expiry_utc` is
    /// neither used nor stored (`credential.Options.now`). Without it, none
    /// of that is done.
    now: ?std.Io.Timestamp = null,
    /// How long the custom transfer agents of an operation have, together,
    /// to end in once told to `terminate`. One still running then is
    /// stopped; what it moved is already in its place.
    agent_end_limit: Io.Duration = default_agent_end_limit,
};

/// How long a custom transfer agent has to end in unless
/// `Options.agent_end_limit` says otherwise: as long as git-lfs waits.
pub const default_agent_end_limit: Io.Duration = aegis.units.Duration(.second, i64).literal("30s").toIoDuration();

/// An access mode git-lfs records for a URL.
pub const Access = enum { none, basic };

/// Something a server taught, under the key git-lfs writes it to.
pub const Learned = struct {
    /// `lfs.<url>.access` or `lfs.<url>.locksverify`.
    key: []const u8,
    value: []const u8,
};

/// A connection to one remote's LFS server, for the life of one operation.
///
/// It is safe to use from several tasks at once: the transfers of one
/// operation share it, and what they learn about credentials is held under a
/// lock.
pub const Client = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    settings: *const Settings,
    /// The remote's name, or a URL.
    remote: []const u8,
    /// What a relative local path is taken against.
    where: Where,
    options: Options,
    /// One HTTP client for each set of connection settings the operation's
    /// URLs need: the engine's (`transportFor`), which only it reads.
    transports: aegis.BlockingGuarded(?*anyopaque) = .init(null),
    /// What the operation's tasks learn and keep between requests.
    shared: aegis.BlockingGuarded(Shared),
    /// What the server or the program last said about a failure.
    said: aegis.BlockingGuarded(Said) = .init(.{}),

    /// What `shared` guards.
    const Shared = struct {
        /// Where everything below that is not freed on its own lives.
        arena: std.heap.ArenaAllocator,
        /// The passphrases that opened client keys, by the key's path, as
        /// git-lfs keeps them in memory: a key is asked for once, however
        /// many hosts it is presented to.
        key_passphrases: std.StringHashMapUnmanaged(aegis.SecretBytes) = .empty,
        endpoints: [2]?Endpoint = .{ null, null },
        ssh_auth: [2]?SshAuth = .{ null, null },
        /// git-lfs's pure-ssh protocol for each operation: not tried yet,
        /// not used, or open.
        ssh_transfers: [2]SshTransferSlot = .{ .untried, .untried },
        /// What ssh said when the pure-ssh protocol did not start.
        ssh_failure: std.ArrayList(u8) = .empty,
        access: std.ArrayList(struct { url: []const u8, mode: Access }) = .empty,
        credentials: std.ArrayList(*Cred) = .empty,
        /// `~/.netrc`, read from the home directory in the environment the
        /// caller granted, and the hosts whose entry a server refused.
        netrc: ?netrc_mod.Netrc = null,
        netrc_refused: std.ArrayList([]const u8) = .empty,
        /// What the server taught, for `remember`.
        learned: std.ArrayList(Learned) = .empty,
    };

    /// What `said` guards.
    const Said = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
    };

    const Cred = struct {
        /// What the helpers are asked about, and what another request for
        /// the same finds it by. In `Shared.arena`.
        parts: credential.Parts,
        session: credential.Session,
        approved: bool = false,
    };

    const SshTransferSlot = union(enum) { untried, none, open: *lfsssh.Transfer };

    pub const OpenOptions = struct { remote: []const u8, where: Where, reach: Options };

    /// Open a client for `remote`. `settings` is borrowed.
    pub fn open(gpa: Allocator, io: Io, settings: *const Settings, with: OpenOptions) Self.Error!Client {
        const remote = with.remote;
        const where = with.where;
        const options = with.reach;
        return .{
            .gpa = gpa,
            .settings = settings,
            .remote = remote,
            .where = where,
            .options = options,
            .shared = .init(.{ .arena = .init(gpa), .netrc = try loadNetrc(gpa, io, options) }),
        };
    }

    /// `$HOME/.netrc`, or `_netrc` on Windows when there is no `.netrc`, as
    /// git-lfs reads it. One that does not parse is not used, as git-lfs
    /// does not use it. A cancel that lands in reading it is returned.
    fn loadNetrc(gpa: Allocator, io: Io, options: Options) (Allocator.Error || Io.Cancelable)!?netrc_mod.Netrc {
        const programs = options.means.programs orelse return null;
        const home = programs.environ.get("HOME") orelse return null;
        if (home.len == 0) return null;
        var dir = Io.Dir.cwd().openDir(io, home, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(io);
        var text = (try readNetrc(gpa, io, dir, ".netrc")) orelse
            (if (builtin.target.os.tag == .windows) try readNetrc(gpa, io, dir, "_netrc") else null) orelse
            return null;
        defer text.deinit(gpa);
        return netrc_mod.Netrc.parse(gpa, text.expose()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MalformedNetrc => null,
        };
    }

    /// The file's text, `null` when it cannot be read, but for a cancel.
    fn readNetrc(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) Io.Cancelable!?aegis.SecretBytes {
        return fs.readSecretFile(gpa, io, dir, name, 1 << 20) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
    }

    /// The `Authorization` a netrc entry gives for `url`'s host, unless the
    /// server refused it already: git-lfs's netrc helper, which asks for the
    /// host as its `getNetrcHostname` reads the URL's (`netrcHost`) and the
    /// URL's user, decoded.
    fn netrcAuth(c: *Client, shared: *Shared, a: Allocator, url: []const u8) Allocator.Error!?struct { header: aegis.SecretBytes, host: []const u8 } {
        const n = &(shared.netrc orelse return null);
        const parts = UrlParts.parse(url) orelse return null;
        const host = netrcHost(parts.authority) orelse return null;
        for (shared.netrc_refused.items) |h| {
            if (std.mem.eql(u8, h, host)) return null;
        }
        const user = if (parts.user) |u| try percentDecode(a, u) else null;
        const m = n.find(host, user) orelse return null;
        return .{ .header = try credential.basicHeader(c.gpa, m.login, m.password), .host = host };
    }

    /// Release everything, forgetting every credential.
    pub fn deinit(c: *Client, io: Io) void {
        const shared = c.shared.teardown();
        for (shared.credentials.items) |cred| {
            cred.session.deinit();
            c.gpa.destroy(cred);
        }
        shared.credentials.deinit(c.gpa);
        if (shared.netrc) |*n| n.deinit();
        shared.netrc_refused.deinit(c.gpa);
        var passphrases = shared.key_passphrases.valueIterator();
        while (passphrases.next()) |p| p.deinit(c.gpa);
        shared.access.deinit(c.gpa);
        shared.learned.deinit(c.gpa);
        for (&shared.ssh_transfers) |*slot| switch (slot.*) {
            .open => |t| t.deinit(io),
            else => {},
        };
        shared.ssh_failure.deinit(c.gpa);
        // Only the network's engine makes transports.
        if (c.options.means.network) |network| engineOf(network).freeTransports(c, io);
        shared.arena.deinit();
        c.* = undefined;
    }

    /// The engine `network` holds for Git LFS.
    fn engineOf(network: *const core.transport.Network) *const Engine {
        return @ptrCast(@alignCast(network.lfs)); // safe: a Network's `lfs` is an Engine, as its doc says
    }

    /// The network's engine for this client's requests: `HttpUnavailable`
    /// without one.
    fn networkEngine(c: *const Client) ErrorNamespace.Error!*const Engine {
        const network = c.options.means.network orelse return error.HttpUnavailable;
        return engineOf(network);
    }

    /// Close the HTTP clients `transportFor` made.
    fn freeTransports(c: *Client, io: Io) void {
        const pool: *TransportPool = @ptrCast(@alignCast(c.transports.teardown().* orelse return)); // safe: only transportFor sets it, to a TransportPool
        for (pool.items.items) |t| {
            t.client.deinit(io);
            t.free(c.gpa);
        }
        pool.items.deinit(c.gpa);
        c.gpa.destroy(pool);
    }

    /// What the server or the program last said about a failure, copied
    /// with `out`.
    pub fn message(c: *Client, io: Io, out: Allocator) Allocator.Error![]u8 {
        var guard = c.said.acquireUncancelable(io);
        defer guard.deinit(io);
        const said = guard.value();
        return out.dupe(u8, said.buf[0..said.len]);
    }

    /// Keep `text` as what `message` says.
    pub fn setMessage(c: *Client, io: Io, text: []const u8) void {
        var guard = c.said.acquireUncancelable(io);
        defer guard.deinit(io);
        const said = guard.value();
        said.len = @min(text.len, said.buf.len);
        @memcpy(said.buf[0..said.len], text[0..said.len]);
    }

    /// Keep `fmt` written with `args` as what `message` says: as much of it
    /// as there is room for, so one that ends in a long reason still says
    /// what comes before.
    pub fn say(c: *Client, io: Io, comptime fmt: []const u8, args: anytype) void {
        var guard = c.said.acquireUncancelable(io);
        defer guard.deinit(io);
        const said = guard.value();
        said.len = printCut(&said.buf, fmt, args).len;
    }

    /// `fmt` written with `args` into `buf`: as much of it as there is room for.
    fn printCut(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
        var w: Io.Writer = .fixed(buf);
        return if (w.print(fmt, args)) |_| w.buffered() else |err| switch (err) {
            error.WriteFailed => w.buffered(),
        };
    }

    fn fail(c: *Client, comptime fmt: []const u8, io: Io, args: anytype, err: ErrorNamespace.Error) ErrorNamespace.Error {
        c.say(io, fmt, args);
        return err;
    }

    /// Write what the server taught to `repo`'s own configuration under
    /// git-lfs's keys, as git-lfs writes them, so the next operation — this
    /// package's or git-lfs's — starts from it: `repo.writeConfig`, which
    /// writes those keys and nothing else. A value the configuration holds
    /// already is not written again.
    pub fn remember(c: *Client, io: Io, repo: *repo_mod.Repository) repo_mod.Repository.WriteConfigError!void {
        var edits: std.ArrayList(repo_mod.Repository.ConfigEdit) = .empty;
        defer edits.deinit(c.gpa);
        {
            // What was learned lives in the arena until `deinit`: the edits
            // borrow it after the lock is given back.
            var guard = c.shared.acquireUncancelable(io);
            defer guard.deinit(io);
            for (guard.value().learned.items) |l| {
                // Only git-lfs's own settings are learned: nothing a server
                // says reaches the repository's format or its other policy.
                aegis.assert.invariant(std.mem.startsWith(u8, l.key, "lfs."), "only git-lfs's own settings are learned");
                if (repo.configuration().get(l.key)) |existing| {
                    if (std.mem.eql(u8, existing, l.value)) continue;
                }
                try edits.append(c.gpa, .{ .set = .{ .name = l.key, .value = l.value } });
            }
        }
        if (edits.items.len != 0) _ = try repo.writeConfig(io, .local, edits.items, .{});
    }

    /// Describe a request that failed for want of a credential, or that the
    /// server forbade, in the caller's `auth_failure`. `cred` is the
    /// helpers' credential it was made with, when it was. Memory that
    /// runs out describing it is the caller's error, not a description cut
    /// short.
    fn describeRefusal(c: *Client, reason: auth_mod.Failure.Reason, status: u16, url: []const u8, said: []const u8, cred: ?*Cred) Allocator.Error!void {
        const described = c.options.auth_failure orelse return;
        const scheme: url_mod.Scheme = if (url_mod.Url.parse(url)) |u| u.scheme else |_| .https;
        try described.begin(c.gpa, reason, scheme, url);
        described.status = status;
        try described.setServerMessage(said);
        described.prompt_available = c.options.prompt != null;
        if (cred) |cr| try cr.session.describeFailure(described, c.options.prompt != null);
    }

    /// The endpoint for `operation`, found once.
    pub fn endpoint(c: *Client, io: Io, operation: Operation) Self.Error!Endpoint {
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        return c.endpointLocked(shared, operation);
    }

    fn endpointLocked(c: *Client, shared: *Shared, operation: Operation) ErrorNamespace.Error!Endpoint {
        const i = @backingInt(operation);
        if (shared.endpoints[i]) |e| return e;
        const e = try findEndpoint(shared.arena.allocator(), c.settings, c.remote, operation, c.where);
        shared.endpoints[i] = e;
        return e;
    }

    /// The API's URL for `operation`, from `git-lfs-authenticate` when the
    /// remote is an ssh one, and the headers that go with it.
    pub fn apiBase(c: *Client, io: Io, operation: Operation) Self.Error!struct { url: []const u8, headers: []const http.Header } {
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        const e = try c.endpointLocked(shared, operation);
        const auth = try c.sshAuthLocked(shared, io, e, operation);
        return .{ .url = auth.href orelse e.url, .headers = auth.headers };
    }

    fn sshAuthLocked(c: *Client, shared: *Shared, io: Io, e: Endpoint, operation: Operation) ErrorNamespace.Error!SshAuth {
        const i = @backingInt(operation);
        if (shared.ssh_auth[i]) |a| {
            // git-lfs keeps an answer until it is five seconds from expiring.
            const now = c.options.now orelse return a;
            if (!a.expiredAt(now)) return a;
            shared.ssh_auth[i] = null;
        }
        const ssh = e.ssh orelse {
            shared.ssh_auth[i] = .{};
            return .{};
        };
        const arena = shared.arena.allocator();
        if (try c.settings.urlGet(arena, "lfs", e.original, "sshtransfer")) |mode| {
            // git-lfs runs git-lfs-authenticate only for `negotiate` and
            // `never`; `always` is the pure-ssh protocol or nothing.
            if (!std.mem.eql(u8, mode, "negotiate") and !std.mem.eql(u8, mode, "never")) {
                return c.fail("git-lfs-authenticate has been disabled by request (lfs.sshtransfer={s}){s}{s}", io, .{
                    mode,
                    if (shared.ssh_failure.items.len != 0) ": " else "",
                    shared.ssh_failure.items,
                }, error.LfsAuthenticateDisabled);
            }
        }
        const programs = c.options.means.programs orelse return error.ProgramsNotGranted;
        const invocation = try sshArguments(arena, programs.environ, c.settings, ssh, operation);
        const retries = std.math.cast(usize, @max(0, c.settings.getInt("lfs.ssh.retries", 5))) orelse std.math.maxInt(usize);
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            var outcome = try program.run(c.gpa, io, programs, invocation, .{ .output = .limited(1 << 20) });
            defer outcome.deinit(c.gpa);
            if (outcome.succeeded()) {
                var auth = try parseAuthenticate(arena, .init(outcome.stdout));
                if (auth.expires_in == 0 and auth.expires_at.isZero()) {
                    auth.expires_in = @max(0, c.settings.getInt("lfs.defaulttokenttl", 0));
                }
                shared.ssh_auth[i] = auth;
                return auth;
            }
            const said = std.mem.trim(u8, outcome.stderr, " \t\r\n");
            const missing = switch (outcome.term) {
                .exited => |code| code == 127 or blk: {
                    var lower_buf: [1024]u8 = undefined;
                    const lower = std.ascii.lowerString(lower_buf[0..@min(said.len, lower_buf.len)], said[0..@min(said.len, lower_buf.len)]);
                    for (authenticate_missing) |needle| {
                        if (std.mem.find(u8, lower, needle) != null) break :blk true;
                    }
                    break :blk false;
                },
                else => false,
            };
            if (missing) {
                // No git-lfs-authenticate on the server: the guessed
                // endpoint, as the server discovery specification says.
                shared.ssh_auth[i] = .{};
                return .{};
            }
            if (attempt >= retries) {
                c.setMessage(io, said);
                return error.LfsAuthenticateFailed;
            }
        }
    }

    /// git-lfs's pure-ssh protocol for `operation`, when the remote is
    /// reached over ssh, `lfs.<url>.sshtransfer` is unset, `negotiate` or
    /// `always`, and `git-lfs-transfer` starts on the server; `null`
    /// otherwise, and the API over HTTP is used, as git-lfs uses it. The
    /// answer is found once per operation.
    pub fn sshTransfer(c: *Client, io: Io, operation: Operation) Self.Error!?*lfsssh.Transfer {
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        const i = @backingInt(operation);
        switch (shared.ssh_transfers[i]) {
            .open => |t| return t,
            .none => return null,
            .untried => {},
        }
        shared.ssh_transfers[i] = .none;
        const e = try c.endpointLocked(shared, operation);
        const ssh = e.ssh orelse return null;
        const arena = shared.arena.allocator();
        if (try c.settings.urlGet(arena, "lfs", e.original, "sshtransfer")) |mode| {
            if (!std.mem.eql(u8, mode, "negotiate") and !std.mem.eql(u8, mode, "always")) return null;
        }
        const programs = c.options.means.programs orelse return error.ProgramsNotGranted;
        const remote = try remoteCommand(arena, "git-lfs-transfer", ssh.path, operation);
        const alone = try sshInvocation(arena, programs.environ, c.settings, .{ .ssh = ssh, .remote_command = remote }, .{ .multiplex = null });
        var first = alone;
        var rest = alone;
        var control_dir: ?[]const u8 = null;
        // Whatever stops this, the directory goes: only a `Transfer` that
        // opened keeps it, and removes it itself.
        errdefer if (control_dir) |d| fs.removeLeftoverTree(io, Io.Dir.cwd(), d);
        const prog = try sshProgram(arena, programs.environ, c.settings);
        if (prog.variant == .ssh and c.settings.getBool("lfs.ssh.automultiplex", builtin.target.os.tag != .windows)) {
            if (try controlDir(arena, io, programs.environ)) |dir| {
                control_dir = dir;
                const path = try arena.print("{s}/lfs.sock", .{dir});
                first = try sshInvocation(arena, programs.environ, c.settings, .{ .ssh = ssh, .remote_command = remote }, .{ .multiplex = .{ .master = true, .control_path = path } });
                rest = try sshInvocation(arena, programs.environ, c.settings, .{ .ssh = ssh, .remote_command = remote }, .{ .multiplex = .{ .master = false, .control_path = path } });
            }
        }
        const t = lfsssh.Transfer.open(c.gpa, io, programs, .{ .first = first, .again = alone, .rest = rest, .control_dir = control_dir, .failure = &shared.ssh_failure }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e2| return e2,
            else => {
                // Not there, or not speaking it: git-lfs-authenticate and
                // HTTP, as git-lfs falls back.
                if (control_dir) |d| fs.removeLeftoverTree(io, Io.Dir.cwd(), d);
                return null;
            },
        };
        shared.ssh_transfers[i] = .{ .open = t };
        return t;
    }

    /// Forget `git-lfs-authenticate`'s answer, so the next request asks
    /// again: what a refused token calls for.
    fn dropSshAuth(shared: *Shared, operation: Operation) void {
        shared.ssh_auth[@backingInt(operation)] = null;
    }

    fn accessFor(c: *Client, shared: *Shared, url: []const u8) ErrorNamespace.Error!Access {
        const plain = try stripUserinfo(shared.arena.allocator(), url);
        for (shared.access.items) |entry| {
            if (std.mem.startsWith(u8, plain, entry.url)) return entry.mode;
        }
        const mode = (try c.settings.urlGet(shared.arena.allocator(), "lfs", plain, "access")) orelse return .none;
        if (std.ascii.eqlIgnoreCase(mode, "basic") or std.ascii.eqlIgnoreCase(mode, "private")) return .basic;
        if (std.ascii.eqlIgnoreCase(mode, "none") or mode.len == 0) return .none;
        return error.LfsAccessUnsupported;
    }

    fn setAccess(c: *Client, shared: *Shared, url: []const u8, mode: Access) ErrorNamespace.Error!void {
        const arena = shared.arena.allocator();
        const plain = try arena.dupe(u8, try stripUserinfo(arena, url));
        try shared.access.insert(c.gpa, 0, .{ .url = plain, .mode = mode });
        try shared.learned.append(c.gpa, .{
            .key = try arena.print("lfs.{s}.access", .{plain}),
            .value = @tagName(mode),
        });
    }

    /// Record that the server has no locking API, under
    /// `lfs.<url>.locksverify`, as git-lfs records it.
    pub fn learnLocksVerify(c: *Client, io: Io, url: []const u8, value: bool) Self.Error!void {
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        const arena = shared.arena.allocator();
        try shared.learned.append(c.gpa, .{
            .key = try arena.print("lfs.{s}.locksverify", .{try stripUserinfo(arena, url)}),
            .value = if (value) "true" else "false",
        });
    }

    /// The URL git-lfs asks the credential helpers about for a request to
    /// `request_url`: the request's own when it is on another host than the
    /// API, else the remote's own URL when that is on the API's host, else
    /// the API's. `null` when a URL carries a password, which is then the
    /// credential, borrowed from the URL.
    fn credentialUrl(c: *Client, shared: *Shared, request_url: []const u8, operation: Operation) ErrorNamespace.Error!struct { url: ?[]const u8, inline_auth: ?Userinfo = null } {
        const arena = shared.arena.allocator();
        const e = try c.endpointLocked(shared, operation);
        const api_url = UrlParts.parse(e.url) orelse return .{ .url = request_url };
        const req = UrlParts.parse(request_url) orelse return .{ .url = request_url };
        if (!std.mem.eql(u8, req.scheme, api_url.scheme) or !std.mem.eql(u8, req.authority, api_url.authority)) {
            return .{ .url = request_url };
        }
        if (api_url.password) |password| return .{ .url = null, .inline_auth = .{ .user = api_url.user orelse "", .password = password } };
        if (try gitRemoteUrl(arena, c.settings, c.remote, .{ .for_push = operation == .upload })) |remote_url| {
            if (UrlParts.parse(remote_url)) |r| {
                if (std.mem.eql(u8, r.scheme, api_url.scheme) and std.mem.eql(u8, r.authority, api_url.authority)) {
                    if (r.password) |password| return .{ .url = null, .inline_auth = .{ .user = r.user orelse "", .password = password } };
                    return .{ .url = remote_url };
                }
            }
        }
        return .{ .url = e.url };
    }

    /// The credential the helpers are asked about for `url`. One for the
    /// operation however many URLs it covers, which is git-lfs's in-memory
    /// cache, kept by what a helper is told rather than by the URL: the
    /// objects of one host share theirs, and a helper is asked once.
    fn credentialFor(c: *Client, shared: *Shared, scratch: Allocator, url: []const u8) ErrorNamespace.Error!*Cred {
        const wanted = try c.credentialParts(scratch, url);
        for (shared.credentials.items) |cred| {
            if (sameParts(cred.parts, wanted)) return cred;
        }
        const arena = shared.arena.allocator();
        const parsed = url_mod.Url.parse(try arena.dupe(u8, url)) catch return error.MalformedUrl;
        const parts: credential.Parts = .{
            .protocol = try arena.dupe(u8, wanted.protocol),
            .host = try arena.dupe(u8, wanted.host),
            .path = if (wanted.path) |p| try arena.dupe(u8, p) else null,
            .username = if (wanted.username) |u| try arena.dupe(u8, u) else null,
        };
        const cred = try c.gpa.create(Cred);
        errdefer c.gpa.destroy(cred);
        cred.* = .{ .parts = parts, .session = .forParts(c.gpa, parsed, parts) };
        try shared.credentials.append(c.gpa, cred);
        return cred;
    }

    fn sameParts(a: credential.Parts, b: credential.Parts) bool {
        return std.mem.eql(u8, a.protocol, b.protocol) and std.mem.eql(u8, a.host, b.host) and
            sameText(a.path, b.path) and sameText(a.username, b.username);
    }

    fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
        return if (a) |x| (if (b) |y| std.mem.eql(u8, x, y) else false) else b == null;
    }

    /// What git-lfs hands `git credential fill` for `url`, as its
    /// `GetCredentialHelper` builds it from Go's `net/url`: the scheme in
    /// lower case, the host with its port as written, the username when
    /// there is one, and the path without its first slash only when
    /// `credential.<url>.useHttpPath` says so.
    fn credentialParts(c: *const Client, arena: Allocator, url: []const u8) ErrorNamespace.Error!credential.Parts {
        const split = UrlParts.parse(url) orelse return error.MalformedUrl;
        const path = try percentDecode(arena, split.path);
        const raw_url = try arena.print("{s}://{s}{s}", .{ split.scheme, split.authority, split.path });
        const use_path = gitLfsBool(try c.settings.urlGet(arena, "credential", raw_url, "usehttppath"), false);
        const user: ?[]const u8 = if (split.user) |u| try percentDecode(arena, u) else null;
        return .{
            .protocol = try std.ascii.allocLowerString(arena, split.scheme),
            .host = try percentDecode(arena, split.authority),
            .path = if (use_path) (if (std.mem.startsWith(u8, path, "/")) path[1..] else path) else null,
            .username = if (user != null and user.?.len != 0) user else null,
        };
    }

    fn credentialOptions(c: *const Client) credential.Options {
        return .{ .config = c.settings.config, .programs = c.options.means.programs, .prompt = c.options.prompt, .now = c.options.now };
    }

    /// Everything a request needs besides its URL and method.
    pub const Request = struct {
        method: http.Method,
        /// Absolute. May carry a user and password, which become the
        /// credential.
        url: []const u8,
        /// The server's own headers for it: an action's, or
        /// `git-lfs-authenticate`'s.
        headers: []const http.Header = &.{},
        body: Body = .none,
        /// A JSON request to the API itself, whose content type and accept
        /// header are the API's.
        api: bool = false,
        /// What the request is for, where its method does not say: a batch
        /// that asks for downloads is a POST. It is whose
        /// `git-lfs-authenticate` answer a refusal ends; `null` reads the
        /// method, as git-lfs does for the credential.
        operation: ?Operation = null,
        /// The server said the request needs no credential of ours: none is
        /// sent, and a 401 to it is the end of the request.
        authenticated: bool = false,
        /// The URL whose `lfs.<url>.access` decides whether a credential is
        /// sent. The request's own when `null`.
        access_url: ?[]const u8 = null,
        /// How often a request that could not be made at all is made again.
        network_retries: u32 = 0,
        /// The `Accept-Encoding` an object's download sends.
        accept: Accept = .default,
        /// Told of every chunk of an `object` body as it goes out, and of
        /// what an attempt sent that is made again.
        on_bytes: ?*BytesSent = null,
        /// Where the bytes of an `object` body the last attempt sent are
        /// counted, so a caller can take them back off its progress when the
        /// request fails.
        sent: ?*u64 = null,
    };

    /// What a download asks to have its body compressed with, as git-lfs's
    /// Go client asks.
    pub const Accept = enum {
        /// `gzip`, as Go's transport asks on its own, for the API.
        default,
        /// No `Accept-Encoding` at all: a request with a `Range`, whose
        /// bytes count from the object's start.
        none,
        gzip,
        /// Only when `lfs.transfer.httpDownloadEncoding` asks for it.
        zstd,
    };

    /// What is told of the bytes of a body as they go out: a node its
    /// owner embeds, found again from the node by `@fieldParentPtr`.
    pub const BytesSent = struct {
        vtable: *const VTable,

        pub const VTable = struct {
            add: *const fn (sent: *BytesSent, n: u64) void,
            /// `n` bytes told of before were an attempt's that is made
            /// again: they go out once more. `null` when what is kept does
            /// not go down.
            takeBack: ?*const fn (sent: *BytesSent, n: u64) void = null,
        };

        pub fn add(sent: *BytesSent, n: u64) void {
            sent.vtable.add(sent, n);
        }

        pub fn takeBack(sent: *BytesSent, n: u64) void {
            if (sent.vtable.takeBack) |call| call(sent, n);
        }
    };

    /// What a request sends.
    pub const Body = union(enum) {
        none,
        bytes: []const u8,
        /// An object in a store, read again for every attempt.
        object: struct { store: *const lfs.Store, pointer: lfs.Pointer },
    };

    /// Make `request`, handling a credential the server asks for and the
    /// redirects git-lfs follows. The answer is open for its body and is the
    /// caller's to `deinit`, whatever its status; one that ends in an error
    /// has left none open.
    pub fn send(c: *Client, io: Io, request: Request) Self.Error!*Exchange {
        const eng = try c.networkEngine();
        const operation: Operation = switch (request.method) {
            .POST, .PUT => .upload,
            else => .download,
        };
        // What one request works out for itself — the URL a redirect led
        // to, the header a credential became — lives here, since the
        // tasks of one operation send at once.
        var scratch_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        var url = request.url;
        // The request as it goes now: a redirect to another host leaves its
        // own `Authorization` behind.
        var current = request;
        var counted: u64 = 0;
        const sent = request.sent orelse &counted;
        current.sent = sent;
        const sent_before = sent.*;
        var redirects: u8 = 0;
        var retries_left = request.network_retries;
        var has_auth = hasHeader(request.headers, "authorization");
        var refusal: Refusal = .{};
        while (true) {
            // What an attempt made again had sent goes out from the start.
            const again = sent.* - sent_before;
            sent.* = sent_before;
            if (again != 0) if (request.on_bytes) |told| told.takeBack(again);
            const access_url = request.access_url orelse url;
            // An `Authorization` the person configured for the URL is the
            // request's own too: git-lfs adds it before it looks for a
            // credential, and then asks for none.
            const carried = has_auth or hasHeader(try c.extraHeaders(scratch, try stripUserinfo(scratch, url)), "authorization");
            const whose: Authorization = if (carried) .request else if (request.authenticated) .server else .client;
            var attempt: Attempt = blk: {
                var guard = try c.shared.acquire(io);
                defer guard.deinit(io);
                const shared = guard.value();
                break :blk try c.authorize(shared, scratch, io, url, access_url, operation, whose, refusal);
            };
            defer attempt.deinit(c.gpa);

            const ex = eng.exchange(c, io, current, url, attempt.headerValue()) catch |err| switch (err) {
                error.ConnectionFailed => {
                    if (retries_left > 0) {
                        retries_left -= 1;
                        continue;
                    }
                    return err;
                },
                else => return err,
            };
            const status = ex.status();
            if (status == .unauthorized) {
                try c.refused(scratch, io, ex, url, access_url, request.operation orelse operation, whose, &attempt, &refusal);
                continue;
            }
            if (status.class() == .success) {
                c.accepted(io, &attempt) catch |err| {
                    ex.deinit(io);
                    return err;
                };
                return ex;
            }
            switch (status) {
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    const location = ex.location() orelse {
                        ex.deinit(io);
                        return c.fail("redirect with no location from {f}", io, .{url_mod.forMessage(url)}, error.HttpStatus);
                    };
                    const resolved = resolveLocation(scratch, url, location);
                    ex.deinit(io);
                    const next = try resolved;
                    if (std.ascii.startsWithIgnoreCase(url, "https:") and std.ascii.startsWithIgnoreCase(next, "http:")) {
                        return error.InsecureRedirect;
                    }
                    redirects += 1;
                    if (redirects >= 3) return error.TooManyRedirects;
                    if (!sameHost(url, next)) {
                        // git-lfs's `NewRequestForRetry` copies the
                        // `Authorization` header only to the same host; the
                        // next host's credential is its own.
                        current.headers = try withoutAuthorization(scratch, current.headers);
                        has_auth = false;
                    }
                    url = next;
                    continue;
                },
                else => return ex,
            }
        }
    }

    /// Whether a redirect from `from` to `to` stays on the host, as
    /// git-lfs compares them: `host[:port]` as written.
    fn sameHost(from: []const u8, to: []const u8) bool {
        const a = UrlParts.parse(from) orelse return false;
        const b = UrlParts.parse(to) orelse return false;
        return std.ascii.eqlIgnoreCase(a.authority, b.authority);
    }

    fn withoutAuthorization(scratch: Allocator, headers: []const http.Header) Allocator.Error![]const http.Header {
        var kept: std.ArrayList(http.Header) = .empty;
        for (headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "authorization")) try kept.append(scratch, h);
        }
        return kept.items;
    }

    /// The last refusal of a request: its challenges and words, for the
    /// helpers and for a failure's description, and how many credentials
    /// were refused.
    const Refusal = struct {
        challenges: []const []const u8 = &.{},
        said: []const u8 = "",
        attempts: u8 = 0,
    };

    /// Who sees to a request's authorization.
    const Authorization = enum {
        /// The client: a URL's own, `.netrc`'s or the helpers'.
        client,
        /// The request, which carries a header: an action's,
        /// `git-lfs-authenticate`'s, or `http.<url>.extraHeader`'s.
        request,
        /// The server, which called the request authenticated
        /// (`Request.authenticated`): nothing is sent.
        server,
    };

    /// What one attempt of a request is sent with.
    const Attempt = struct {
        /// Its own copy, wiped when the attempt is let go: the credential
        /// it came from may be refused and wiped by another task meanwhile.
        header: ?aegis.SecretBytes = null,
        /// The helpers' credential the header is, to approve or reject.
        cred: ?*Cred = null,
        /// The host whose `.netrc` entry the header is.
        netrc_host: ?[]const u8 = null,
        access: Access = .none,

        fn deinit(a: *Attempt, gpa: Allocator) void {
            if (a.header) |*h| h.deinit(gpa);
            a.* = undefined;
        }

        fn headerValue(a: *const Attempt) ?[]const u8 {
            return if (a.header) |*h| h.expose() else null;
        }

        /// The credential the attempt went with, or null when it went with
        /// none or another task has had it refused since: what the shared
        /// one holds now is another, which this attempt's answer says
        /// nothing about. Holds `Client.shared`.
        fn current(a: *const Attempt) Allocator.Error!?*Cred {
            const cr = a.cred orelse return null;
            const holds = try cr.session.authorization() orelse return null;
            return if (std.mem.eql(u8, holds, a.headerValue().?)) cr else null;
        }
    };

    /// The authorization for an attempt at `url`, as git-lfs chooses it:
    /// none unless it is the client's to see to (`whose`); under basic
    /// access a URL's own, else `.netrc`'s, else the helpers', told the last
    /// refusal's challenges; under none, only a password written in the URL.
    /// Holds `c.shared`.
    fn authorize(
        c: *Client,
        shared: *Shared,
        scratch: Allocator,
        io: Io,
        url: []const u8,
        access_url: []const u8,
        operation: Operation,
        whose: Authorization,
        refusal: Refusal,
    ) ErrorNamespace.Error!Attempt {
        var attempt: Attempt = .{ .access = try c.accessFor(shared, access_url) };
        if (whose != .client) return attempt;
        if (attempt.access != .basic) {
            // A password in the URL is sent whatever the access mode, as
            // git-lfs sends it.
            if (UrlParts.parse(url)) |parts| {
                if (parts.password) |password| attempt.header = try credential.basicHeaderFromUrl(c.gpa, parts.user orelse "", password);
            }
            return attempt;
        }
        const found = try c.credentialUrl(shared, url, operation);
        if (found.inline_auth) |u| {
            attempt.header = try credential.basicHeaderFromUrl(c.gpa, u.user, u.password);
            return attempt;
        }
        if (try c.netrcAuth(shared, scratch, found.url.?)) |n| {
            // `.netrc` comes before every helper, as in git-lfs, and what
            // it gives is not stored with them.
            attempt.header = n.header;
            attempt.netrc_host = n.host;
            return attempt;
        }
        const cred_url = found.url orelse return attempt;
        const cr = try c.credentialFor(shared, scratch, cred_url);
        if (try cr.session.authorization() == null) {
            // The server's challenges go to the helpers as `wwwauth[]`,
            // unless git-lfs's `credential.<url>.skipwwwauth` says not.
            const skip = gitLfsBool(try c.settings.urlGet(scratch, "credential", cred_url, "skipwwwauth"), false);
            try cr.session.setChallenges(if (skip) &.{} else refusal.challenges);
            const filled = cr.session.fill(io, c.credentialOptions()) catch |err| {
                try c.describeRefusal(switch (err) {
                    error.CredentialHelperQuit => .helper_quit,
                    error.ProgramsNotGranted => .programs_not_granted,
                    else => if (refusal.attempts > 0) .refused else .no_credential,
                }, 401, url, refusal.said, cr);
                if (err == error.CredentialsUnavailable)
                    return c.fail("no credential for {f}", io, .{url_mod.forMessage(cred_url)}, error.AuthenticationFailed);
                return err;
            };
            if (!filled) {
                try c.describeRefusal(.declined, 401, url, refusal.said, cr);
                return c.fail("no credential for {f}", io, .{url_mod.forMessage(cred_url)}, error.AuthenticationFailed);
            }
        }
        const h = try cr.session.authorization() orelse return error.AuthenticationFailed;
        attempt.header = try secretCopy(c.gpa, h);
        attempt.cred = cr;
        return attempt;
    }

    /// A success of `attempt`: the credential it went with approved, once.
    fn accepted(c: *Client, io: Io, attempt: *const Attempt) ErrorNamespace.Error!void {
        if (attempt.cred == null) return;
        // The credential is the shared list's.
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const cr = try attempt.current() orelse return;
        if (cr.approved) return;
        cr.approved = true;
        try cr.session.setChallenges(&.{});
        try cr.session.approve(io, c.credentialOptions());
    }

    /// A 401 to `attempt`: its credential rejected, unless another task has
    /// had it refused already, and the next attempt prepared — another
    /// `.netrc` host, basic access, or another credential — or the request
    /// failed: after three credentials, and at once where the authorization
    /// was not the client's to see to (`whose`), of which nothing is
    /// learned. What `git-lfs-authenticate` handed over, `operation`'s
    /// requests are not sent with again.
    fn refused(
        c: *Client,
        scratch: Allocator,
        io: Io,
        ex: *Exchange,
        url: []const u8,
        access_url: []const u8,
        operation: Operation,
        whose: Authorization,
        attempt: *const Attempt,
        refusal: *Refusal,
    ) ErrorNamespace.Error!void {
        const offers = ex.authenticateOffers();
        const challenges = ex.challenges(scratch);
        const said = ex.refusalText(scratch, io);
        ex.deinit(io);
        refusal.challenges = try challenges;
        refusal.said = try said;
        var guard = try c.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        if (try attempt.current()) |cr| {
            cr.approved = false;
            // git-lfs asks a helper that said `continue=1` again, and
            // rejects any other credential.
            if (cr.session.multistage) cr.session.nextRound() else try cr.session.reject(io, c.credentialOptions());
        }
        if (attempt.netrc_host) |h| {
            try shared.netrc_refused.append(c.gpa, try shared.arena.allocator().dupe(u8, h));
            return;
        }
        if (whose != .client) {
            // A header the server itself handed over — an action's, or
            // git-lfs-authenticate's — or one configured, that it does not
            // take, or a request it said needs none.
            if (whose == .request) dropSshAuth(shared, operation);
            try c.describeRefusal(.refused, 401, url, refusal.said, null);
            return c.fail("HTTP 401 from {f}", io, .{url_mod.forMessage(url)}, error.AuthenticationFailed);
        }
        if (attempt.access == .none) {
            if (!offers.basic and offers.other) return error.LfsAccessUnsupported;
            try c.setAccess(shared, access_url, .basic);
            return;
        }
        refusal.attempts += 1;
        if (refusal.attempts >= 3) {
            try c.describeRefusal(.refused, 401, url, refusal.said, attempt.cred);
            return c.fail("HTTP 401 from {f}", io, .{url_mod.forMessage(url)}, error.AuthenticationFailed);
        }
    }

    fn exchangeOnce(c: *Client, io: Io, request: Request, url: []const u8, auth_header: ?[]const u8) ErrorNamespace.Error!*Exchange {
        const state = try c.gpa.create(ExchangeState);
        errdefer c.gpa.destroy(state);
        state.* = .{ .exchange = .{ .client = c, .engine = &uplink_engine, .arena = .init(c.gpa) } };
        const ex = &state.exchange;
        errdefer ex.arena.deinit();
        const a = ex.arena.allocator();

        const request_url = try a.dupe(u8, try stripUserinfo(a, url));
        const parsed = url_mod.Url.parse(request_url) catch return c.fail("malformed URL {f}", io, .{url_mod.forMessage(request_url)}, error.MalformedUrl);
        if ((parsed.scheme != .http and parsed.scheme != .https) or parsed.host.len == 0) {
            return c.fail("malformed URL {f}", io, .{url_mod.forMessage(request_url)}, error.MalformedUrl);
        }

        // Go's order, as git-lfs's client writes a request: its user
        // agent, then the rest.
        var headers: std.ArrayList(http.Header) = .empty;
        try headers.append(a, .{ .name = "User-Agent", .value = user_agent });
        if (auth_header) |h| try headers.append(a, .{ .name = "Authorization", .value = h });
        // A server's `Transfer-Encoding: chunked` asks for the body in
        // chunks; that header, `Content-Length` and `Host` are never sent
        // as given, as git-lfs's client never sends them.
        var chunked = false;
        var content_type: ?[]const u8 = null;
        if (request.api) {
            try headers.append(a, .{ .name = "Accept", .value = media_type });
            if (request.body != .none) content_type = media_type ++ "; charset=utf-8";
        } else if (request.body == .object and !hasHeader(request.headers, "content-type")) {
            content_type = try c.objectContentType(a, io, request_url, request.body.object.store, &request.body.object.pointer);
        }
        if (hasHeader(request.headers, "content-type")) content_type = null;
        if (content_type) |t| try headers.append(a, .{ .name = "Content-Type", .value = t });
        // `http.<url>.extraHeader`, as git-lfs adds it to every request; but
        // a request goes with one authorization, which many a server insists
        // on, and the one it was given comes before the one configured.
        const authorized = auth_header != null or hasHeader(request.headers, "authorization");
        for (try c.extraHeaders(a, request_url)) |h| {
            if (framingHeader(h.name)) continue;
            if (authorized and std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
            try headers.append(a, h);
        }
        for (request.headers) |h| {
            try checkHeader(h.name, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "authorization") and auth_header != null) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) chunked = std.mem.eql(u8, h.value, "chunked");
            if (framingHeader(h.name)) continue;
            try headers.append(a, h);
        }
        // What Go's transport asks for on its own, unless the request
        // counts bytes from a `Range`.
        switch (request.accept) {
            .default, .gzip => try headers.append(a, .{ .name = "Accept-Encoding", .value = "gzip" }),
            .zstd => try headers.append(a, .{ .name = "Accept-Encoding", .value = "zstd" }),
            .none => {},
        }

        ex.accept = request.accept;
        const transport = try c.transportFor(a, io, request_url);
        ex.url = request_url;
        const method: uplink.Method = .{ .name = @tagName(request.method) };
        switch (request.body) {
            .none => try c.sendWhole(io, ex, transport, method, headers.items, if (request.method.requestHasBody()) .{ .bytes = "" } else .none),
            .bytes => |bytes| try c.sendWhole(io, ex, transport, method, headers.items, .{ .bytes = bytes }),
            .object => |o| {
                var owned = (o.store.open(io, &o.pointer) catch |err| return if (err == error.Canceled) error.Canceled else c.fail("{s}", io, .{@errorName(err)}, error.ConnectionFailed)) orelse
                    return c.fail("object {s} is not in the store", io, .{&o.pointer.oid}, error.HttpStatus);
                defer owned.deinit(io);
                var outgoing = transport.begin(io, .{
                    .method = method,
                    .url = request_url,
                    .headers = headers.items,
                    .body = .{ .streamed = .{ .length = if (chunked) null else o.pointer.size } },
                    .diagnostics = &UplinkExchange.state(ex).diagnostics,
                }) catch |err| return c.clientFailed(io, &UplinkExchange.state(ex).diagnostics, err, request_url);
                defer outgoing.deinit(io);
                const finished = if (c.writeObject(io, &outgoing, owned.borrow().*, request)) |_| outgoing.finish(io) else |err| switch (err) {
                    // A write that failed is `finish`'s to answer: by the
                    // server's answer where one came before it, or by its
                    // reason, a cancel among them.
                    error.WriteFailed => outgoing.finish(io),
                    else => |e| return e,
                };
                UplinkExchange.state(ex).response = finished catch |err| return c.clientFailed(io, &UplinkExchange.state(ex).diagnostics, err, request_url);
            },
        }
        ex.in_flight = true;
        return ex;
    }

    /// Write the object `request` sends, `file`, as the body of `outgoing`:
    /// the whole of it, or what goes before the server answers without the
    /// rest. Why a write failed is known to `outgoing.finish`.
    fn writeObject(c: *Client, io: Io, outgoing: *uplink.Outgoing, file: Io.File, request: Request) (ErrorNamespace.Error || Io.Writer.Error)!void {
        var chunk: [64 * 1024]u8 = undefined;
        var fr = lfs_input.stream(io, file, &.{});
        const object_end: aegis.io.ReadEnd = .fromFile(&fr);
        var left = request.body.object.pointer.size;
        while (left > 0) {
            const want: usize = @intCast(@min(left, chunk.len));
            const n = object_end.reader().readSliceShort(chunk[0..want]) catch |err| switch (object_end.settle(err)) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => return c.fail("upload: reading the object", io, .{}, error.ConnectionFailed),
            };
            if (n == 0) return c.fail("upload: the object is shorter than its pointer", io, .{}, error.ConnectionFailed);
            try outgoing.writer().writeAll(chunk[0..n]);
            left -= n;
            if (request.sent) |count| count.* += n;
            if (request.on_bytes) |cb| cb.add(n);
            // Answered without the rest: it is not read for nothing.
            if (outgoing.answered()) return;
        }
    }

    /// Send `ex`'s request with a body given whole, and read its answer's head.
    fn sendWhole(c: *Client, io: Io, ex: *Exchange, transport: *uplink.Client, method: uplink.Method, headers: []const http.Header, body: uplink.Request.Body) ErrorNamespace.Error!void {
        UplinkExchange.state(ex).response = transport.send(io, .{
            .method = method,
            .url = ex.url,
            .headers = headers,
            .body = body,
            .diagnostics = &UplinkExchange.state(ex).diagnostics,
        }) catch |err| return c.clientFailed(io, &UplinkExchange.state(ex).diagnostics, err, ex.url);
    }

    /// What an uplink client can fail with: a request, or the end of one
    /// whose body was written as it came.
    const ClientError = uplink.Client.SendError || uplink.Outgoing.FinishError;

    /// An error of the HTTP client's, as this module names it, with why in
    /// the message. A timeout is a connection that failed, which git-lfs
    /// retries as it retries any.
    fn clientFailed(c: *Client, io: Io, diagnostics: *const uplink.Diagnostics, err: ClientError, url: []const u8) ErrorNamespace.Error {
        const where = url_mod.forMessage(url);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.ConnectionFailed => c.fail("the connection failed ({t}): {f}", io, .{ diagnostics.stage, where }, error.ConnectionFailed),
            error.InvalidHostName => c.fail("not a host name: {f}", io, .{where}, error.ConnectionFailed),
            error.UnknownHostName => c.fail("no such host: {f}", io, .{where}, error.ConnectionFailed),
            error.NoAddressReturned => c.fail("the host has no address: {f}", io, .{where}, error.ConnectionFailed),
            error.NameServerFailure => c.fail("no name server answered: {f}", io, .{where}, error.ConnectionFailed),
            error.DetectingNetworkConfigurationFailed, error.ResolvConfParseFailed => c.fail("the system's name configuration could not be read: {f}", io, .{where}, error.ConnectionFailed),
            error.SystemResources => c.fail("out of resources looking the host up: {f}", io, .{where}, error.ConnectionFailed),
            error.FileNotFound => c.fail("the socket's path names no file: {f}", io, .{where}, error.ConnectionFailed),
            error.ConcurrencyUnavailable => c.fail("no task to look the host up with: {f}", io, .{where}, error.ConnectionFailed),
            error.AccessDenied, error.OptionUnsupported, error.AddressFamilyMismatch => |named| c.fail("the connection failed ({s}): {f}", io, .{ @errorName(named), where }, error.ConnectionFailed),
            error.TimedOut => c.fail("timed out: {f}", io, .{where}, error.ConnectionFailed),
            error.BodyIncomplete, error.BodyTooLong => c.fail("upload cut short: {f}", io, .{where}, error.ConnectionFailed),
            error.TlsFailed => c.fail("TLS: {s}: {f}", io, .{ if (diagnostics.tls_error) |e| @errorName(e) else "handshake failed", where }, error.ConnectionFailed),
            error.ProxyAuthenticationRequired => c.fail("the proxy wants credentials: {f}", io, .{where}, error.ProxyAuthenticationRequired),
            error.ProxyRefused => c.fail("the proxy answered {d}: {f}", io, .{ diagnostics.proxy_status orelse 0, where }, error.ProxyRefused),
            error.ProxyAuthMethodUnsupported => c.fail("the proxy asks for {s}: {f}", io, .{ if (diagnostics.proxy_offered.len != 0) diagnostics.proxy_offered.slice() else "?", where }, error.ProxyAuthMethodUnsupported),
            error.ProxyHostUnreachable, error.ProxyAddressUnsupported, error.ProxyProtocolError => |named| c.fail("{s}: {f}", io, .{ @errorName(named), where }, switch (named) {
                error.ProxyHostUnreachable => error.ProxyHostUnreachable,
                error.ProxyAddressUnsupported => error.ProxyAddressUnsupported,
                else => error.ProxyProtocolError,
            }),
            error.HttpProtocolError => c.fail("not an HTTP answer, or an encoding it cannot read: {f}", io, .{where}, error.MalformedResponse),
            error.CertificateBundleUnreadable => c.fail("the system's certificates", io, .{}, error.SslCertificateUnreadable),
            error.ClientCertificateRejected => c.fail("the server refused the client certificate ({s}): {f}", io, .{ if (diagnostics.tls_error) |e| @errorName(e) else "?", where }, error.ClientCertificateRejected),
            error.ClientCertificateSchemeUnsupported => c.fail("no signature scheme the server takes: {f}", io, .{where}, error.ClientCertificateSchemeUnsupported),
            error.InvalidUrl, error.UnsupportedScheme => c.fail("malformed URL {f}", io, .{where}, error.MalformedUrl),
            error.InvalidHeader => c.fail("a header no request can carry: {f}", io, .{where}, error.InvalidHttpHeader),
            error.InvalidBody, error.BodyReadFailed, error.ExchangeOver, error.InvalidProxy, error.BodyNotReplayable, error.TooManyRedirects, error.InsecureRedirect, error.InvalidRedirect, error.CredentialsUnavailable, error.PrepareFailed, error.NamedPipeUnsupported, error.ExtendedConnectUnsupported => aegis.assert.never("a whole body is bytes, an object's is written as it comes, `finish` runs once, the proxy is fixed, no redirect, retry, credential or hook is uplink's, and no named pipe or extended CONNECT is asked for"),
        };
    }

    /// The type an upload is sent as when its action names none: told from
    /// the object's first bytes, as git-lfs tells it, unless
    /// `lfs.<url>.contenttype` turns that off.
    fn objectContentType(c: *Client, a: Allocator, io: Io, url: []const u8, store: *const lfs.Store, pointer: *const lfs.Pointer) ErrorNamespace.Error![]const u8 {
        const setting = try c.settings.urlGet(a, "lfs", url, "contenttype");
        if (!gitLfsBool(setting, true)) return "application/octet-stream";
        var owned = (store.open(io, pointer) catch |err| return if (err == error.Canceled) error.Canceled else c.fail("{s}", io, .{@errorName(err)}, error.ConnectionFailed)) orelse
            return c.fail("object {s} is not in the store", io, .{&pointer.oid}, error.HttpStatus);
        defer owned.deinit(io);
        const file = owned.borrow().*;
        var head: [mime_sniff.sniff_len]u8 = undefined;
        const n = lfs_input.at(io, file, &head, 0) catch |err| return if (err == error.Canceled) error.Canceled else c.fail("upload: reading the object", io, .{}, error.ConnectionFailed);
        return mime_sniff.contentType(head[0..n]);
    }

    fn extraHeaders(c: *Client, a: Allocator, url: []const u8) ErrorNamespace.Error![]const http.Header {
        const values = try c.settings.urlGetAll(a, "http", url, "extraheader");
        var out: std.ArrayList(http.Header) = .empty;
        for (values) |text| {
            const colon = std.mem.findScalar(u8, text, ':') orelse continue;
            const name = std.mem.trim(u8, text[0..colon], " \t");
            const value = std.mem.trim(u8, text[colon + 1 ..], " \t");
            try checkHeader(name, value);
            try out.append(a, .{ .name = name, .value = value });
        }
        return out.items;
    }

    /// The HTTP client for a request to `url`, with the settings git-lfs
    /// would use for it: git's TLS settings for the URL from
    /// `http_settings.zig`, which git-lfs reads as git does, the proxy
    /// git-lfs's own rules choose (`proxyFor`), and git-lfs's timeouts
    /// (`timeoutsFor`), and git-lfs's client certificate for the host
    /// (`clientCertificate`).
    fn transportFor(c: *Client, scratch: Allocator, io: Io, request_url: []const u8) ErrorNamespace.Error!*uplink.Client {
        const url = url_mod.Url.parse(request_url) catch return c.fail("malformed URL {f}", io, .{url_mod.forMessage(request_url)}, error.MalformedUrl);
        const environ: ?*const std.process.Environ.Map = if (c.options.means.programs) |p| p.environ else null;
        const settings = http_settings.resolve(scratch, io, url, .{ .config = c.settings.config, .environ = environ }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidHttpSetting => return c.fail("an http.* setting for {f} does not parse", io, .{url_mod.forMessage(request_url)}, error.InvalidHttpSetting),
            error.Canceled => return error.Canceled,
        };
        var ca_info: ?[]const u8 = null;
        var ca_path: ?[]const u8 = null;
        var verify = true;
        // git-lfs reads the host's client certificate whatever the scheme,
        // and a key it cannot open fails a plain request too.
        const cert_files = try c.clientCertificateFiles(scratch, url, environ);
        if (url.scheme == .https) {
            verify = settings.ssl_verify;
            ca_info = settings.ca_info;
            ca_path = settings.ca_path;
        }
        const proxy = try c.proxyFor(scratch, request_url, url);
        const timeouts = try timeoutsFor(c.settings, scratch, url);
        const key = try scratch.print("{s}\x00{s}\x00{s}\x00{}\x00{d}\x00{s}\x00{s}", .{
            proxy orelse "",
            ca_info orelse "",
            ca_path orelse "",
            verify,
            if (timeouts.activity) |d| aegis.units.Duration(.nanosecond, i96).fromIoDuration(d, .exact).raw() else -1,
            if (cert_files) |f| f.cert else "",
            if (cert_files) |f| f.key orelse "" else "",
        });

        var guard = try c.transports.acquire(io);
        defer guard.deinit(io);
        const handle = guard.value();
        if (handle.* == null) {
            const pool = try c.gpa.create(TransportPool);
            pool.* = .{};
            handle.* = pool;
        }
        const pool: *TransportPool = @ptrCast(@alignCast(handle.*.?)); // safe: set to a TransportPool just above, or before
        for (pool.items.items) |t| {
            if (std.mem.eql(u8, t.key, key)) return &t.client;
        }
        const t = try c.gpa.create(Transport);
        t.* = .{
            .key = c.gpa.dupe(u8, key) catch |err| {
                c.gpa.destroy(t);
                return err;
            },
            .arena = .init(c.gpa),
            .client = undefined,
        };
        errdefer t.free(c.gpa);
        const arena = t.arena.allocator();
        var tls_options: uplink.tls.ClientOptions = .{ .verify = if (verify) .full else .none };
        if (cert_files) |files| {
            t.client_auth = try c.clientCertificate(arena, io, files);
            tls_options.client_auth = t.client_auth;
        }
        if (verify and (ca_info != null or ca_path != null)) {
            t.trust = try c.trust(arena, io, settings, environ);
            tls_options.trust = t.trust;
        }
        var chosen: ?uplink.Proxy = null;
        if (proxy) |text| {
            var p = try c.useProxy(arena, io, text);
            // Go hands an https proxy the same TLS settings as the target,
            // the client certificate included.
            p.tls.client_auth = tls_options.client_auth;
            chosen = p;
        }
        // As many kept as transfers run at once, as git-lfs keeps them.
        const transfers: u16 = @intCast(std.math.clamp(c.settings.getInt("lfs.concurrenttransfers", 8), 1, std.math.maxInt(u16)));
        t.client = .init(c.gpa, .{
            .proxy = if (chosen) |p| .{ .fixed = p } else .none,
            .tls = tls_options,
            .timeouts = timeouts,
            // Every request names its own Accept-Encoding, as Go's
            // transport and git-lfs write it, or none (a resumed range):
            // the codings asked for are undone by Exchange.reader.
            .decompress = false,
            .pool = .{ .max_idle_per_route = transfers, .max_idle = transfers },
            // git-lfs's redirects and retries are its own, decided here.
            // What a kept connection fails under before any answer goes once
            // more over another, as Go's transport sends it again.
            .redirects = .none,
            .retries = .{ .max_attempts = 1 },
        });
        errdefer t.client.deinit(io);
        try pool.items.append(c.gpa, t);
        return &t.client;
    }

    /// git-lfs's client certificate for `url`'s host: `http.sslCert` and
    /// `http.sslKey` for `https://<host>/`, by git-lfs's URL match, both or
    /// neither; `~` expanded, as git-lfs expands it.
    fn clientCertificateFiles(c: *Client, scratch: Allocator, url: url_mod.Url, environ: ?*const std.process.Environ.Map) ErrorNamespace.Error!?client_cert.Files {
        const host_url = if (url.port) |port|
            try scratch.print("https://{s}:{d}/", .{ url.host, port })
        else
            try scratch.print("https://{s}/", .{url.host});
        const key = try c.settings.urlGet(scratch, "http", host_url, "sslkey") orelse return null;
        const cert = try c.settings.urlGet(scratch, "http", host_url, "sslcert") orelse return null;
        return .{ .cert = try expandHome(scratch, cert, environ), .key = try expandHome(scratch, key, environ) };
    }

    /// Read the certificate and key. A key in OpenSSL's encrypted PEM is
    /// opened as git-lfs opens it: the helpers are asked for
    /// `cert:///<key's path>` — `protocol=cert`, no host, the key's path,
    /// an empty username. The helpers are told nothing after: git-lfs's
    /// approval of a passphrase that opens the key, and its rejection of
    /// one that does not, go to its own cache in memory and no further,
    /// which relic keeps as `key_passphrases`.
    /// relic opens an encrypted PKCS #8 key the same way, which git-lfs
    /// does not read at all.
    fn clientCertificate(c: *Client, arena: Allocator, io: Io, files: client_cert.Files) ErrorNamespace.Error!cloak.ClientAuth {
        const key_path = client_cert.keyPath(files);
        var session: ?credential.Session = null;
        defer if (session) |*s| s.deinit();
        var passphrase: ?[]const u8 = null;
        if (try client_cert.keyIsEncrypted(c.gpa, io, files)) {
            // Git LFS names the key with slashes on Windows, unlike Git's
            // own certificate helper request.
            if (c.knownPassphrase(io, key_path)) |known| {
                passphrase = known;
            } else {
                const helper_path = try arena.dupe(u8, key_path);
                if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, helper_path, '\\', '/');
                session = .forCertificate(c.gpa, helper_path);
                const s = &session.?;
                if (try s.fill(io, c.credentialOptions())) passphrase = s.exposePassword();
            }
        }
        const auth = client_cert.load(c.gpa, io, files, .{ .passphrase = passphrase }) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                error.SslClientCertificateUnreadable => c.fail("error reading client cert file {s}", io, .{files.cert}, err),
                else => c.fail("error reading client key file {s}: {s}", io, .{ key_path, @errorName(err) }, err),
            };
        };
        if (session != null) if (passphrase) |p| {
            var guard = c.shared.acquireUncancelable(io);
            defer guard.deinit(io);
            const shared = guard.value();
            const a = shared.arena.allocator();
            // A passphrase kept is never replaced, so one handed out stays.
            if (!shared.key_passphrases.contains(key_path)) {
                const key = try a.dupe(u8, key_path);
                var kept = try secretCopy(c.gpa, p);
                errdefer kept.deinit(c.gpa);
                try shared.key_passphrases.put(a, key, kept);
            }
        };
        return auth;
    }

    /// The passphrase that opened the key at `path` before, if one did.
    fn knownPassphrase(c: *Client, io: Io, path: []const u8) ?[]const u8 {
        var guard = c.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        const shared = guard.value();
        return if (shared.key_passphrases.getPtr(path)) |p| p.expose() else null;
    }

    /// Trust `http.sslCAInfo` in place of the system's certificates, and
    /// `http.sslCAPath` besides them, as `smart_http` does for git.
    fn trust(c: *Client, arena: Allocator, io: Io, settings: http_settings.Settings, environ: ?*const std.process.Environ.Map) ErrorNamespace.Error!cloak.Trust.Snapshot {
        const sources: authorities.Sources = .{
            .ca_info = if (settings.ca_info) |raw| try expandHome(arena, raw, environ) else null,
            .ca_path = if (settings.ca_path) |raw| try expandHome(arena, raw, environ) else null,
        };
        var failed: authorities.Failed = undefined;
        return authorities.load(c.gpa, io, sources, &failed) catch |err| switch (err) {
            error.SslCertificateUnreadable => switch (failed) {
                .ca_info => c.fail("{s}", io, .{settings.ca_info_from orelse "http.sslCAInfo"}, error.SslCertificateUnreadable),
                .system => c.fail("the system's certificates", io, .{}, error.SslCertificateUnreadable),
                .ca_path => c.fail("http.sslCAPath", io, .{}, error.SslCertificateUnreadable),
            },
            else => |e| e,
        };
    }

    /// The proxy `text` names, as Go's client — git-lfs's — goes through
    /// it: a plain HTTP request whole, with its absolute URL, and an
    /// `https` one through a `CONNECT` tunnel asked for in Go's words, the
    /// proxy's credential from its URL. Its strings are `arena`'s.
    fn useProxy(c: *Client, arena: Allocator, io: Io, text: []const u8) ErrorNamespace.Error!uplink.Proxy {
        var proxy = uplink.Proxy.parse(arena, text, .uppercase) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidProxy => c.fail("unsupported proxy URL", io, .{}, error.InvalidProxy),
        };
        if (proxy.credential) |*cred| cred.method = .basic;
        // Go's CONNECT: its user agent, then the answer.
        const lines = try arena.dupe(http.Header, &.{
            .{ .name = "User-Agent", .value = "Go-http-client/1.1" },
            .{ .name = "Proxy-Authorization", .value = "" },
        });
        proxy.connect_headers = lines;
        return proxy;
    }

    /// The proxy git-lfs's rules choose for `url`, which are not curl's:
    /// `http.<url>.proxy` by git-lfs's URL match when it is not empty; else
    /// for an `https` URL `HTTPS_PROXY`, then `https_proxy`; then for any
    /// URL `HTTP_PROXY`, then `http_proxy`, then `all_proxy` or `ALL_PROXY`. None for a
    /// host `NO_PROXY`, else `no_proxy`, names, or for `localhost` and a
    /// loopback address, by Go's rules (`uplink.Proxy.bypassed`).
    fn proxyFor(c: *Client, scratch: Allocator, request_url: []const u8, url: url_mod.Url) ErrorNamespace.Error!?[]const u8 {
        const environ: ?*const std.process.Environ.Map = if (c.options.means.programs) |p| p.environ else null;
        var chosen: ?[]const u8 = null;
        if (try c.settings.urlGet(scratch, "http", request_url, "proxy")) |v| {
            if (v.len != 0) chosen = v;
        }
        const remote_key = try scratch.print("remote.{s}.proxy", .{c.remote});
        if (try c.settings.get(scratch, remote_key)) |v| {
            if (v.len == 0) return null;
            chosen = v;
        }
        if (chosen == null) {
            if (environ) |env| chosen = uplink.Proxy.environmentValue(env, url.scheme == .https, .uppercase);
        }
        const proxy = chosen orelse return null;
        const no_proxy = if (environ) |env| uplink.Proxy.noProxyValue(env, .uppercase) else "";
        const port = url.port orelse @as(u16, if (url.scheme == .https) 443 else 80);
        if (uplink.Proxy.bypassed(no_proxy, url.host, port, .uppercase)) return null;
        return proxy;
    }

    /// A request to the API for `operation`: `<endpoint>/<suffix>`, with
    /// `git-lfs-authenticate`'s headers for an ssh remote and the API's
    /// media type. A token the server refuses is asked for again once.
    pub const ApiRequest = struct { operation: Operation, method: http.Method, suffix: []const u8, body: ?[]const u8 = null, network_retries: u32 = 0 };
    pub fn api(c: *Client, io: Io, request: ApiRequest) Self.Error!*Exchange {
        const operation = request.operation;
        const method = request.method;
        const suffix = request.suffix;
        const body = request.body;
        const network_retries = request.network_retries;
        var asked_again = false;
        while (true) {
            const base = try c.apiBase(io, operation);
            const e = try c.endpoint(io, operation);
            if (e.isLocal()) return c.fail("{f} is a repository on this machine and has no LFS API", io, .{url_mod.forMessage(e.url)}, error.LfsEndpointUnknown);
            const url = blk: {
                var guard = try c.shared.acquire(io);
                defer guard.deinit(io);
                break :blk try joinUrl(guard.value().arena.allocator(), base.url, suffix);
            };
            const ex = c.send(io, .{
                .method = method,
                .url = url,
                .headers = base.headers,
                .body = if (body) |b| .{ .bytes = b } else .none,
                .api = true,
                .operation = operation,
                .access_url = e.url,
                .network_retries = network_retries,
            }) catch |err| switch (err) {
                error.AuthenticationFailed => {
                    if (base.headers.len != 0 and !asked_again) {
                        asked_again = true;
                        continue;
                    }
                    return err;
                },
                else => return err,
            };
            return ex;
        }
    }

    /// The JSON body of an API answer that is not a success: its `message`,
    /// or the status, kept as the client's message, and the error that
    /// names it.
    pub fn failStatus(c: *Client, io: Io, ex: *Exchange, what: []const u8) Self.Error {
        const status = ex.status();
        const said = try c.noteStatusText(io, ex, what);
        if (status == .forbidden) {
            var guard = c.shared.acquireUncancelable(io);
            defer guard.deinit(io);
            try c.describeRefusal(.forbidden, 403, ex.url, said, null);
        }
        return if (status == .unauthorized or status == .forbidden) error.AuthenticationFailed else error.HttpStatus;
    }

    /// Keep an answer's status and the server's reason as the client's
    /// message. A cancel that lands in reading the reason is returned.
    pub fn noteStatus(c: *Client, io: Io, ex: *Exchange, what: []const u8) Io.Cancelable!void {
        _ = try c.noteStatusText(io, ex, what);
    }

    /// `noteStatus`, returning the server's reason, in the exchange's
    /// arena.
    fn noteStatusText(c: *Client, io: Io, ex: *Exchange, what: []const u8) Io.Cancelable![]const u8 {
        const status = ex.status();
        const body = ex.readAll(io, 64 * 1024) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => Unparsed.init(""),
        };
        const reason = if (isJsonType(ex.header("content-type") orelse "")) parseJson(Reason, ex.arena.allocator(), body, .http) catch Reason{} else Reason{};
        c.say(io, "{s}: HTTP {d}{s}{s}", .{
            what,
            @backingInt(status),
            if (reason.message.len != 0) ": " else "",
            reason.message,
        });
        return reason.message;
    }
};

/// An HTTP client and the settings it was made for: a proxy, the
/// certificates to trust or none, and the timeouts.
const Transport = struct {
    key: []const u8,
    arena: std.heap.ArenaAllocator,
    client: uplink.Client,
    /// `http.sslCAInfo` and `http.sslCAPath`, when they name authorities.
    trust: ?cloak.Trust.Snapshot = null,
    client_auth: ?cloak.ClientAuth = null,

    /// Free what the client was made with, which no client uses any
    /// more.
    fn free(t: *Transport, gpa: Allocator) void {
        if (t.trust) |tr| tr.deinit();
        if (t.client_auth) |a| a.deinit();
        t.arena.deinit();
        gpa.free(t.key);
        gpa.destroy(t);
    }
};

const TransportPool = struct {
    items: std.ArrayList(*Transport) = .empty,
};

const ExchangeState = struct {
    exchange: Exchange,
    diagnostics: uplink.Diagnostics = .{},
    response: uplink.Response = undefined,
};

/// A request made and its answer, open for the body.
pub const Exchange = struct {
    pub const Error = ErrorNamespace.Error;

    /// Owned with its network state in one allocation, an `ExchangeState`'s
    /// `exchange`.
    client: *Client,
    /// The engine that made it, which reads its answer.
    engine: *const Engine,
    arena: std.heap.ArenaAllocator,
    /// Where the request went, without a credential, in the exchange's
    /// arena.
    url: []const u8 = "",
    in_flight: bool = false,
    /// The codings the request asked for, which `reader` undoes.
    accept: Client.Accept = .none,
    /// A gzip body's decoder, over the client's undecoded bytes.
    inflate: warp.Inflate.Reader = undefined,
    /// A zstd body's decoder, over the client's undecoded bytes; null for
    /// any other body.
    decompress: ?warp.zstd.Decompress.Reader = null,
    body: ?*Io.Reader = null,

    /// The answer's status.
    pub fn status(ex: *const Exchange) http.Status {
        return ex.engine.status(ex);
    }

    /// A header of the answer, or `null`.
    pub fn header(ex: *const Exchange, name: []const u8) ?[]const u8 {
        return ex.engine.header(ex, name);
    }

    fn location(ex: *const Exchange) ?[]const u8 {
        return ex.header("location");
    }

    /// Which schemes a refusal's `WWW-Authenticate` and `LFS-Authenticate`
    /// offer.
    pub const Offers = struct { basic: bool = false, other: bool = false };

    /// The server's `LFS-Authenticate` values, then its `WWW-Authenticate`
    /// ones, into `a`: what git-lfs hands the helpers as `wwwauth[]`.
    fn challenges(ex: *const Exchange, a: Allocator) Allocator.Error![]const []const u8 {
        return ex.engine.challenges(ex, a);
    }

    /// What the server said in refusing, into `a`: the API's `message`, or
    /// a `text/plain` body, at most 4 KiB. Empty when it said nothing
    /// readable; a cancel that lands in reading it is returned.
    fn refusalText(ex: *Exchange, a: Allocator, io: Io) Io.Cancelable![]const u8 {
        const content_type = ex.header("content-type") orelse return "";
        const body = ex.readAll(io, 4096) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return "",
        };
        if (std.ascii.startsWithIgnoreCase(content_type, "text/plain")) return a.dupe(u8, body.readForParse()) catch "";
        if (!isJsonType(content_type)) return "";
        const reason = parseJson(Reason, a, body, .http) catch return "";
        return reason.message;
    }

    fn authenticateOffers(ex: *const Exchange) Offers {
        return ex.engine.authenticateOffers(ex);
    }

    /// `Retry-After` in seconds: a number, or an HTTP date counted from
    /// `Options.now` when the caller gave one.
    pub fn retryAfter(ex: *const Exchange) ?Io.Duration {
        const value = ex.header("retry-after") orelse return null;
        return parseRetryAfter(value, ex.client.options.now);
    }

    /// The body, read as it arrives, decompressed as its
    /// `Content-Encoding` says. The HTTP client hands every body over as
    /// it came, since each request names its own `Accept-Encoding`; the
    /// codings are undone here. A body whose one coding is gzip is
    /// inflated when the request asked for gzip, as Go's transport does
    /// for git-lfs; one whose coding is zstd is decoded with the window
    /// its first frame's header asks for, as git-lfs's decoder gives it,
    /// up to the same limit. Any other coding is handed over as it came.
    /// The end settles a failed read through the response's own failure,
    /// a cancel as `Canceled`.
    ///
    /// `most` is what the caller takes of the decoded body. A zstd body is
    /// given memory for no more, whatever window it asks for, and one that
    /// holds more fails the read (`isTooLong`); of any other body the caller
    /// counts what comes. The first call's holds for the exchange.
    pub fn reader(ex: *Exchange, io: Io, most: aegis.units.Bytes(u64)) Self.Error!aegis.io.ReadEnd {
        return .init(try ex.decoded(io, most), ex, causeOf);
    }

    /// Whether a read of the body failed because it holds more than the
    /// `most` that `reader` was given.
    pub fn isTooLong(ex: *const Exchange) bool {
        const decompress = if (ex.decompress) |*d| d else return false;
        const err = decompress.err() orelse return false;
        return err == error.OutputTooLarge;
    }

    fn causeOf(context: *const anyopaque) ?anyerror {
        const ex: *const Exchange = @ptrCast(@alignCast(context)); // safe: reader passes an Exchange
        return ex.engine.failure(ex);
    }

    fn decoded(ex: *Exchange, io: Io, most: aegis.units.Bytes(u64)) Self.Error!*Io.Reader {
        if (ex.body) |r| return r;
        return ex.engine.decoded(ex, io, most);
    }

    /// The body over the client's undecoded bytes, `raw`, and the codings
    /// the answer names: inflated or decompressed where the request asked
    /// for it, a zstd body to `most` bytes.
    fn decode(ex: *Exchange, raw: *Io.Reader, only: ?Coding, most: aegis.units.Bytes(u64)) Self.Error!*Io.Reader {
        if (only == .gzip and (ex.accept == .default or ex.accept == .gzip)) {
            const options: warp.Inflate.Options = .{ .accept = .gzip };
            const buffer = try ex.arena.allocator().alloc(u8, options.windowLen() + 4096);
            ex.inflate = warp.Inflate.Reader.init(raw, buffer, options) catch aegis.assert.never("gzip's default window, and the buffer holds it and a read");
            ex.body = &ex.inflate.interface;
        } else if (only == .zstd) {
            // No match reaches back past the first byte.
            const history = @min(try zstdWindow(raw), most.raw());
            const buffer = try ex.arena.allocator().alloc(u8, history + (1 << 17) + 4096);
            ex.decompress = .init(raw, buffer, .{ .max_output = most });
            ex.body = &ex.decompress.?.interface;
        } else ex.body = raw;
        return ex.body.?;
    }

    /// The window a zstd body's first frame needs, read from its header
    /// without taking it off the stream: at least the standard's 8 MiB,
    /// and at most `zstd_window_max`, past which the body is refused.
    fn zstdWindow(raw: *Io.Reader) ErrorNamespace.Error!u32 {
        const head = raw.peek(18) catch raw.buffered();
        const default: u32 = 8 << 20;
        const frame = warp.zstd.frameHeader(head, .standard) catch |err| return switch (err) {
            error.WindowTooLarge => error.LfsZstdWindowTooLarge,
            error.InvalidStream, error.Truncated => default,
        };
        const size = switch (frame) {
            .zstd => |frame_header| frame_header.window_size,
            .skippable => return default,
        };
        if (size > zstd_window_max) return error.LfsZstdWindowTooLarge;
        return @intCast(@max(size, default));
    }

    /// The whole body, up to `limit` bytes, owned by the exchange.
    /// The body, as JSON, as git-lfs's `lfshttp.DecodeJSON` takes an
    /// answer: only under a `Content-Type` of `application/vnd.git-lfs+json`
    /// or `application/json` (`isJsonType`). Any other is
    /// `error.MalformedResponse`, with git-lfs's "Expected JSON type" as the
    /// client's message.
    pub fn readJson(ex: *Exchange, io: Io, limit: usize) Self.Error!Unparsed {
        const content_type = ex.header("content-type") orelse "";
        if (!isJsonType(content_type)) {
            ex.client.say(io, "Expected JSON type, got: \"{f}\"", .{std.zig.fmtString(content_type)});
            return error.MalformedResponse;
        }
        return ex.readAll(io, limit);
    }

    pub fn readAll(ex: *Exchange, io: Io, limit: usize) Self.Error!Unparsed {
        const body = try ex.reader(io, .fromRaw(limit));
        return .init(body.reader().allocRemaining(ex.arena.allocator(), .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.StreamTooLong,
            error.ReadFailed => switch (body.settle(error.ReadFailed)) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => return if (ex.isTooLong()) error.StreamTooLong else if (ex.isOutOfMemory()) error.OutOfMemory else ex.client.fail("reading the answer: {s}", io, .{ex.bodyError()}, error.ConnectionFailed),
            },
        });
    }

    /// Whether a read of the body failed for want of memory, not by the
    /// server's doing: a new attempt is no answer to that.
    pub fn isOutOfMemory(ex: *const Exchange) bool {
        const failure = ex.engine.failure(ex) orelse return false;
        return failure == error.OutOfMemory;
    }

    /// The reason a read of the body failed.
    pub fn bodyError(ex: *const Exchange) []const u8 {
        const failure = ex.engine.failure(ex) orelse return "the body ended early";
        return switch (failure) {
            error.TimedOut => "timed out",
            else => |err| @errorName(err),
        };
    }

    /// Give the connection back and release everything.
    pub fn deinit(ex: *Exchange, io: Io) void {
        ex.engine.deinit(ex, io);
    }
};

/// The one coding of a body that `Exchange.reader` undoes.
const Coding = enum { gzip, zstd };

/// Git LFS's HTTP engine: what a client's requests are made with and
/// their answers read through, over uplink's client with cloak's
/// certificates, keys and trust. relic reaches it only through a
/// `relic.transport.Network`, whose `lfs` it is: `relic_net.network`'s.
pub const Engine = struct {
    /// Make one request to `url` with `auth_header`, no credential asked
    /// for and no redirect followed: `Client.send` does both.
    exchange: *const fn (c: *Client, io: Io, request: Client.Request, url: []const u8, auth_header: ?[]const u8) Error!*Exchange,
    /// Close the HTTP clients the engine made for `c`.
    freeTransports: *const fn (c: *Client, io: Io) void,
    status: *const fn (ex: *const Exchange) http.Status,
    header: *const fn (ex: *const Exchange, name: []const u8) ?[]const u8,
    challenges: *const fn (ex: *const Exchange, a: Allocator) Allocator.Error![]const []const u8,
    authenticateOffers: *const fn (ex: *const Exchange) Exchange.Offers,
    /// Why a read of the answer's body failed, or `null`.
    failure: *const fn (ex: *const Exchange) ?anyerror,
    /// The answer's body, its codings undone and `most` kept to as
    /// `Exchange.reader` says.
    decoded: *const fn (ex: *Exchange, io: Io, most: aegis.units.Bytes(u64)) Error!*Io.Reader,
    deinit: *const fn (ex: *Exchange, io: Io) void,
};

/// The engine relic makes, over uplink and cloak: `relic_net.network`'s
/// `lfs`. A function, so that only what calls it compiles the engine.
pub fn engine() *const Engine {
    return &uplink_engine;
}

/// What this file's tests reach a server over: relic's network, with
/// this engine for Git LFS, as `relic_net.network` holds it.
const test_network: core.transport.Network = core.wire.engines.network(&uplink_engine);

const uplink_engine: Engine = .{
    .exchange = Client.exchangeOnce,
    .freeTransports = Client.freeTransports,
    .status = UplinkExchange.status,
    .header = UplinkExchange.header,
    .challenges = UplinkExchange.challenges,
    .authenticateOffers = UplinkExchange.authenticateOffers,
    .failure = UplinkExchange.failure,
    .decoded = UplinkExchange.decoded,
    .deinit = UplinkExchange.deinit,
};

/// What `engine` reads an answer with: uplink's response, held beside the
/// exchange in an `ExchangeState`.
const UplinkExchange = struct {
    fn state(ex: *Exchange) *ExchangeState {
        return @fieldParentPtr("exchange", ex);
    }

    fn held(ex: *const Exchange) *const ExchangeState {
        return @fieldParentPtr("exchange", ex);
    }

    fn status(ex: *const Exchange) http.Status {
        return held(ex).response.status;
    }

    fn header(ex: *const Exchange, name: []const u8) ?[]const u8 {
        return held(ex).response.headers.get(name);
    }

    fn challenges(ex: *const Exchange, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "lfs-authenticate", "www-authenticate" }) |name| {
            var it = held(ex).response.headers.iterator();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, name)) try out.append(a, try a.dupe(u8, h.value));
            }
        }
        return out.items;
    }

    fn authenticateOffers(ex: *const Exchange) Exchange.Offers {
        var offers: Exchange.Offers = .{};
        var it = held(ex).response.headers.iterator();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "www-authenticate") and !std.ascii.eqlIgnoreCase(h.name, "lfs-authenticate")) continue;
            const value = std.mem.trim(u8, h.value, " \t");
            const end = std.mem.findAny(u8, value, " \t") orelse value.len;
            if (std.ascii.eqlIgnoreCase(value[0..end], "basic")) offers.basic = true else offers.other = true;
        }
        return offers;
    }

    fn failure(ex: *const Exchange) ?anyerror {
        return held(ex).response.failure();
    }

    fn decoded(ex: *Exchange, io: Io, most: aegis.units.Bytes(u64)) Error!*Io.Reader {
        const raw = state(ex).response.reader(io);
        const codings = uplink.wire.coding.Codings.of(&state(ex).response.headers) catch uplink.wire.coding.Codings{};
        const only: ?Coding = if (codings.len != 1) null else switch (codings.items[0]) {
            .gzip => .gzip,
            .zstd => .zstd,
            else => null,
        };
        return ex.decode(raw, only, most);
    }

    fn deinit(ex: *Exchange, io: Io) void {
        const c = ex.client;
        const owned = state(ex);
        // The allocation also contains ex, so free it after invalidation.
        defer c.gpa.destroy(owned);
        if (ex.in_flight) owned.response.deinit(io);
        ex.arena.deinit();
        ex.* = undefined;
    }
};

/// A remote's LFS server and this repository's side of it, open for one
/// operation: the settings, the client, and the store objects come from and
/// go to.
pub const Server = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    settings: Settings,
    client: Client,
    /// The repository's store and its fetch settings.
    lfs: lfs.Lfs,
    /// The working tree's absolute path, or the repository's for a bare
    /// one: what a relative local remote is taken against.
    base_path: [:0]u8,
    /// The remote's name, or a URL.
    remote: []u8,
    /// `FETCH_HEAD`, for the endpoint's last resort.
    fetch_head: ?[]u8 = null,
    /// The ref a download's batch names, as git-lfs names it whatever is
    /// fetched: `downloadRef`.
    download_ref: []u8 = &.{},
    /// The object directories the repository's alternates name, read once
    /// through its object database: where git-lfs looks for reference
    /// copies of an object before it asks a server.
    alternates: odb_mod.Alternates = undefined,

    /// Errors from opening a server.
    pub const OpenError = ErrorNamespace.Error || Settings.LoadRepoError || lfs.Lfs.LoadError || Io.Dir.RealPathFileAllocError;

    /// Open `remote` — a remote's name or a URL — of `repo`, or with `null`
    /// the remote git-lfs would use for a download: `defaultRemote`. Nothing
    /// is sent until an operation asks. `repo` is borrowed for as long as
    /// the server is open.
    pub fn open(gpa: Allocator, io: Io, repo: *repo_mod.Repository, remote: ?[]const u8, options: Options) OpenError!*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .settings = undefined,
            .client = undefined,
            .lfs = undefined,
            .base_path = undefined,
            .remote = undefined,
        };
        s.base_path = try (repo.workDirectory() orelse repo.commonDirectory()).realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(s.base_path);
        s.settings = try .loadRepo(gpa, io, repo);
        errdefer s.settings.deinit();
        {
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const chosen = remote orelse blk: {
                // A branch with no commit yet is no branch to git-lfs, whose
                // current ref comes from resolving `HEAD`.
                const head = try repo.head(io);
                defer if (head) |h| repo.allocator().free(h.name);
                const branch = if (head != null) try repo.refStore().currentBranch(scratch.allocator(), io) else null;
                break :blk try defaultRemote(scratch.allocator(), &s.settings, branch, .download);
            };
            s.remote = try gpa.dupe(u8, chosen);
        }
        errdefer gpa.free(s.remote);
        s.fetch_head = try repo.refStore().special().readAll(gpa, io, .fetch_head);
        errdefer if (s.fetch_head) |f| gpa.free(f);
        s.download_ref = try downloadRef(gpa, io, repo, &s.settings);
        errdefer gpa.free(s.download_ref);
        s.lfs = try lfs.Lfs.load(gpa, &s.settings, .{ .common_dir = .of(repo.commonDirectory()), .shared = repo.sharedPermissions() });
        errdefer s.lfs.deinit();
        s.alternates = try repo.objectDatabase().listAlternates(gpa, io);
        errdefer s.alternates.deinit();
        s.client = try Client.open(gpa, io, &s.settings, .{ .remote = s.remote, .where = .{ .base = s.base_path, .fetch_head = s.fetch_head }, .reach = options });
        return s;
    }

    /// Close everything.
    pub fn deinit(s: *Server, io: Io) void {
        const gpa = s.gpa;
        s.client.deinit(io);
        s.alternates.deinit();
        s.lfs.deinit();
        s.settings.deinit();
        gpa.free(s.base_path);
        gpa.free(s.remote);
        if (s.fetch_head) |f| gpa.free(f);
        gpa.free(s.download_ref);
        gpa.destroy(s);
    }

    /// The repository's store.
    pub fn store(s: *const Server) *const lfs.Store {
        return &s.lfs.store;
    }
};

/// Errors from `downloadRef` and `lockRef`.
pub const DownloadRefError = Error || refs_mod.ReadError;

/// The ref git-lfs names in every download's batch, whatever the download
/// is for: the branch `HEAD` is on, or its `branch.<name>.merge` when that
/// is set; `HEAD` when it is detached; and nothing on a branch with no
/// commit yet, which git-lfs cannot resolve. The result is the caller's.
pub fn downloadRef(gpa: Allocator, io: Io, repo: *repo_mod.Repository, settings: *const Settings) DownloadRefError![]u8 {
    const head = (try repo.head(io)) orelse return gpa.dupe(u8, "");
    defer repo.allocator().free(head.name);
    if (!std.mem.startsWith(u8, head.name, "refs/heads/")) return gpa.dupe(u8, head.name);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const key = try a.print("branch.{s}.merge", .{head.name["refs/heads/".len..]});
    if (try settings.get(a, key)) |merge| return gpa.dupe(u8, merge);
    return gpa.dupe(u8, head.name);
}

/// The ref git-lfs names when it takes, lists or gives back a lock at
/// `remote`: the one a push of the branch `HEAD` is on goes to there. Under
/// `push.default` `upstream` or `tracking` that is `branch.<name>.merge`,
/// and under `simple`, the default, too when `remote` is the branch's own;
/// otherwise, and where there is no such setting, it is the branch. `HEAD`
/// when it is detached. The result is in `arena`.
pub fn lockRef(arena: Allocator, io: Io, repo: *repo_mod.Repository, settings: *const Settings, remote: []const u8) DownloadRefError![]const u8 {
    const branch = (try repo.refStore().currentBranch(arena, io)) orelse return "HEAD";
    const local = try arena.print("refs/heads/{s}", .{branch});
    const default = (try settings.get(arena, "push.default")) orelse "simple";
    const tracks = if (std.mem.eql(u8, default, "upstream") or std.mem.eql(u8, default, "tracking"))
        true
    else if (std.mem.eql(u8, default, "simple"))
        std.mem.eql(u8, (try settings.get(arena, try arena.print("branch.{s}.remote", .{branch}))) orelse "", remote)
    else
        false;
    if (!tracks) return local;
    const merge = (try settings.get(arena, try arena.print("branch.{s}.merge", .{branch}))) orelse return local;
    return if (merge.len != 0) merge else local;
}

fn expandHome(arena: Allocator, path: []const u8, environ: ?*const std.process.Environ.Map) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, path, "~/")) return path;
    const env = environ orelse return path;
    const home = env.get("HOME") orelse return path;
    return std.Io.Dir.path.join(arena, &.{ home, path[2..] });
}

/// git-lfs's timeouts for a request to `url`: `lfs.dialtimeout` and
/// `lfs.tlstimeout` in seconds, 30 when unset or below one; and
/// `lfs.https://<host>.activitytimeout`, or `lfs.activitytimeout`, 30
/// when unset and none at all when zero or not a number. The host is
/// looked up under `https://` whatever the URL's scheme, as git-lfs looks
/// it up.
fn timeoutsFor(settings: *const Settings, scratch: Allocator, url: url_mod.Url) Error!uplink.Timeouts {
    const dial = settings.getInt("lfs.dialtimeout", 0);
    const handshake = settings.getInt("lfs.tlstimeout", 0);
    const host_url = if (url.port) |port|
        try scratch.print("https://{s}:{d}", .{ url.host, port })
    else
        try scratch.print("https://{s}", .{url.host});
    var activity: i64 = 30;
    if (try settings.urlGet(scratch, "lfs", host_url, "activitytimeout")) |text| {
        activity = decimal.goInt(i64, std.mem.trim(u8, text, " \t")) orelse 0;
    }
    return .{
        .connect = seconds(if (dial < 1) 30 else dial),
        .handshake = seconds(if (handshake < 1) 30 else handshake),
        .activity = if (activity > 0) seconds(activity) else null,
    };
}

/// `n` seconds, none for a number below zero.
fn seconds(n: i64) Io.Duration {
    return aegis.units.Duration(.second, i64).fromRaw(@max(n, 0)).toIoDuration();
}

/// How long a `Retry-After` value asks to wait, as git-lfs reads it: whole
/// seconds, or with `now` an HTTP date, a date gone by being no wait at all.
/// Any count of seconds a `u64` holds is a wait, however long, for the
/// caller to hold against `lfs.transfer.maxRetryTime`.
pub fn parseRetryAfter(value: []const u8, now: ?Io.Timestamp) ?Io.Duration {
    const text = std.mem.trim(u8, value, " \t");
    // A u64 of seconds is under 2^94 nanoseconds, well inside a Duration's i96.
    if (decimal.goInt(u64, text)) |n| return aegis.units.Duration(.second, u64).fromRaw(n).toIoDuration();
    const at = time_text.parseHttpDate(text) orelse return null;
    const from = gitdate.seconds(now orelse return null);
    return aegis.units.Duration(.second, i64).fromRaw(@max(0, at - from)).toIoDuration();
}

/// A private directory for OpenSSH's control socket, as git-lfs makes one:
/// in `XDG_RUNTIME_DIR`, else `/tmp` on macOS, whose own temporary
/// directory makes a socket path too long, else `TMPDIR` or `/tmp`. `null`
/// when none can be made, and ssh runs unshared. A cancel that lands in
/// making it is returned.
fn controlDir(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) (Allocator.Error || Io.Cancelable)!?[]const u8 {
    const base = environ.get("XDG_RUNTIME_DIR") orelse if (builtin.target.os.tag == .macos)
        "/tmp"
    else
        (environ.get("TMPDIR") orelse "/tmp");
    var name_buf: [64]u8 = undefined;
    const name = fs.tempName(io, &name_buf, "sock-");
    const dir = try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), name });
    const private: Io.File.Permissions = if (builtin.target.os.tag == .windows) .default_dir else .fromMode(0o700);
    Io.Dir.cwd().createDir(io, dir, private) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return dir;
}

/// A boolean as git-lfs reads one: unset or empty is `fallback`, and a
/// word it does not know is false.
pub fn gitLfsBool(value: ?[]const u8, fallback: bool) bool {
    const v = value orelse return fallback;
    if (v.len == 0) return fallback;
    for ([_][]const u8{ "true", "1", "on", "yes", "t" }) |word| {
        if (std.ascii.eqlIgnoreCase(v, word)) return true;
    }
    return false;
}

/// A header the HTTP client writes itself, from the request, and never
/// from what a server or the configuration hands over.
fn framingHeader(name: []const u8) bool {
    for ([_][]const u8{ "content-length", "transfer-encoding", "host" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

fn hasHeader(headers: []const http.Header, name: []const u8) bool {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    }
    return false;
}

/// A URL's user and password.
const Userinfo = struct { user: []const u8, password: []const u8 };

/// `bytes` in an owner of its own that wipes them.
fn secretCopy(gpa: Allocator, bytes: []const u8) Allocator.Error!aegis.SecretBytes {
    var out = try aegis.SecretBytes.init(gpa, bytes.len);
    out.replace(bytes) catch aegis.assert.never("a new allocation of the bytes' length, apart from them");
    return out;
}

/// The URL without `user[:password]@`, in `a` when there was one to take
/// out.
pub fn stripUserinfo(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const sep = std.mem.find(u8, url, "://") orelse return url;
    const start = sep + 3;
    const path_at = std.mem.findAnyPos(u8, url, start, "/?#") orelse url.len;
    const at = std.mem.findScalarLast(u8, url[start..path_at], '@') orelse return url;
    return std.mem.concat(a, u8, &.{ url[0..start], url[start + at + 1 ..] });
}

/// `prefix` and `suffix` with one slash between them, as git-lfs joins
/// them.
pub fn joinUrl(a: Allocator, prefix: []const u8, suffix: []const u8) Allocator.Error![]const u8 {
    if (std.mem.endsWith(u8, prefix, "/")) return a.print("{s}{s}", .{ prefix, suffix });
    return a.print("{s}/{s}", .{ prefix, suffix });
}

/// `location` taken against `base`, as a redirect is.
fn resolveLocation(a: Allocator, base: []const u8, location: []const u8) Error![]const u8 {
    if (UrlParts.parse(location) != null) return a.dupe(u8, location);
    const sep = std.mem.find(u8, base, "://") orelse return error.MalformedUrl;
    // `//host/path` names another host, under the same scheme.
    if (std.mem.startsWith(u8, location, "//")) return a.print("{s}:{s}", .{ base[0..sep], location });
    const origin_end = std.mem.findAnyPos(u8, base, sep + 3, "/?#") orelse base.len;
    if (location.len != 0 and location[0] == '/') return a.print("{s}{s}", .{ base[0..origin_end], location });
    const path_end = std.mem.findAnyPos(u8, base, origin_end, "?#") orelse base.len;
    const dir_end = std.mem.findScalarLast(u8, base[origin_end..path_end], '/') orelse 0;
    return a.print("{s}/{s}", .{ base[0 .. origin_end + dir_end], location });
}

const testing = std.testing;
const expect = shakedown.expect;

fn testSettings(text: []const u8, file_text: ?[]const u8) !struct { config: *Config, settings: Settings } {
    const config = try testing.allocator.create(Config);
    errdefer testing.allocator.destroy(config);
    config.* = try Config.parseText(testing.allocator, text, .local);
    errdefer config.deinit();
    var settings: Settings = .{ .gpa = testing.allocator, .config = config };
    if (file_text) |t| settings.file = try Config.parseText(testing.allocator, t, .local);
    return .{ .config = config, .settings = settings };
}

fn freeSettings(t: anytype) void {
    var s = t.settings;
    s.deinit();
    t.config.deinit();
    testing.allocator.destroy(t.config);
}

test "the endpoint is found where git-lfs looks for it, in git-lfs's order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { config: []const u8, remote: []const u8 = "origin", op: Operation = .download, want: []const u8 };
    const cases = [_]Case{
        .{ .config = "[remote \"origin\"]\nurl = https://git.example.com/org/repo.git\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = https://git.example.com/org/repo\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = https://git.example.com/org/repo/\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = git@git.example.com:org/repo.git\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = ssh://git@git.example.com:2222/org/repo.git\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = git://git.example.com/org/repo.git\n", .want = "https://git.example.com/org/repo.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = https://a/r.git\nlfsurl = https://lfs.example.com/r\n", .want = "https://lfs.example.com/r" },
        .{ .config = "[remote \"origin\"]\nurl = https://a/r.git\nlfsurl = https://lfs/r\nlfspushurl = https://push/r\n", .op = .upload, .want = "https://push/r" },
        .{ .config = "[remote \"origin\"]\nurl = https://a/r.git\npushurl = https://p/r.git\n", .op = .upload, .want = "https://p/r.git/info/lfs" },
        .{ .config = "[lfs]\nurl = https://lfs.example.com/all\n[remote \"origin\"]\nlfsurl = https://ignored\n", .want = "https://lfs.example.com/all" },
        .{ .config = "[lfs]\nurl = https://u\npushurl = https://p\n", .op = .upload, .want = "https://p" },
        .{ .config = "[remote \"other\"]\nurl = https://o/r.git\n[remote \"origin\"]\nurl = https://a/r.git\n", .remote = "other", .want = "https://o/r.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = https://a/r.git\n", .remote = "nothere", .want = "https://a/r.git/info/lfs" },
        .{ .config = "[url \"https://mirror.example.com/\"]\ninsteadOf = gh:\n[remote \"origin\"]\nurl = gh:org/repo\n", .want = "https://mirror.example.com/org/repo.git/info/lfs" },
        .{ .config = "", .remote = "https://direct.example.com/r.git", .want = "https://direct.example.com/r.git/info/lfs" },
        .{ .config = "[remote \"origin\"]\nurl = /srv/repo.git\n", .want = "file:///srv/repo.git" },
    };
    for (cases) |case| {
        var t = try testSettings(case.config, null);
        defer freeSettings(&t);
        const e = try findEndpoint(a, &t.settings, case.remote, case.op, .{ .base = "/work" });
        try testing.expectEqualStrings(case.want, e.url);
    }
    {
        var t = try testSettings("[remote \"origin\"]\nurl = ssh://git@host.example:2222/org/repo.git\n", null);
        defer freeSettings(&t);
        const e = try findEndpoint(a, &t.settings, "origin", .download, .{});
        try testing.expectEqualStrings("git@host.example", e.ssh.?.user_and_host);
        try testing.expectEqualStrings("2222", e.ssh.?.port.?);
        try testing.expectEqualStrings("/org/repo.git", e.ssh.?.path);
    }
    {
        var t = try testSettings("[remote \"origin\"]\nurl = host.example:org/repo.git\n", null);
        defer freeSettings(&t);
        const e = try findEndpoint(a, &t.settings, "origin", .download, .{});
        try testing.expectEqualStrings("host.example", e.ssh.?.user_and_host);
        try testing.expectEqualStrings("org/repo.git", e.ssh.?.path);
    }
    {
        // `git lfs env` names both of these so, the two slashes included.
        var t = try testSettings("[remote \"origin\"]\nurl = git@host.example:/srv/git/repo.git\n", null);
        defer freeSettings(&t);
        const e = try findEndpoint(a, &t.settings, "origin", .download, .{});
        try testing.expectEqualStrings("https://host.example//srv/git/repo.git/info/lfs", e.url);
        try testing.expectEqualStrings("/srv/git/repo.git", e.ssh.?.path);
        const env: std.process.Environ.Map = .init(testing.allocator);
        const inv = try sshArguments(a, &env, &t.settings, e.ssh.?, .download);
        try testing.expectEqualStrings("git-lfs-authenticate /srv/git/repo.git download", inv.argv[inv.argv.len - 1]);
    }
    {
        var t = try testSettings("", null);
        defer freeSettings(&t);
        try testing.expectError(error.LfsEndpointUnknown, findEndpoint(a, &t.settings, "origin", .download, .{}));
    }
}

test "a repository on this machine is opened by the path its URL names, and by a plain path as it is given" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const windows = builtin.target.os.tag == .windows;
    const Case = struct { url: []const u8, path: ?[]const u8 };
    for ([_]Case{
        .{ .url = "file:///srv/repo.git", .path = "/srv/repo.git" },
        .{ .url = "file:///srv/my%20repo.git", .path = "/srv/my repo.git" },
        .{ .url = "FILE:///srv/my%20repo.git", .path = "/srv/my repo.git" },
        // git leaves a malformed escape as it is.
        .{ .url = "file:///srv/50%/repo.git", .path = "/srv/50%/repo.git" },
        .{ .url = "file://localhost/srv/repo.git", .path = if (windows) "//localhost/srv/repo.git" else "/srv/repo.git" },
        .{ .url = "file:///C:/srv/my%20repo.git", .path = if (windows) "C:/srv/my repo.git" else "/C:/srv/my repo.git" },
        // No URL, so nothing in it is an escape.
        .{ .url = if (windows) "C:/srv/a%20b.git" else "/srv/a%20b.git", .path = if (windows) "C:/srv/a%20b.git" else "/srv/a%20b.git" },
        .{ .url = "https://host.example/srv/repo.git", .path = null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.url});
        const config = try a.print("[lfs]\nurl = {s}\n", .{case.url});
        var t = try testSettings(config, null);
        defer freeSettings(&t);
        const e = try findEndpoint(a, &t.settings, "origin", .download, .{});
        try testing.expectEqual(case.path != null, e.isLocal());
        if (case.path) |path| try testing.expectEqualStrings(path, e.local_path.?);
    }
    var t = try testSettings("[lfs]\nurl = file://nowhere\n", null);
    defer freeSettings(&t);
    try testing.expectError(error.LfsEndpointUnknown, findEndpoint(a, &t.settings, "origin", .download, .{}));
}

test "a redirect's Location is taken against the URL asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "http://other.example/o", "http://other.example/o" },
        .{ "//cdn.example/objects/ab?sig=1", "https://cdn.example/objects/ab?sig=1" },
        .{ "/objects/ab", "https://lfs.example/objects/ab" },
        .{ "ab", "https://lfs.example/x/ab" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try resolveLocation(a, "https://lfs.example/x/y?z=/", case[0]));
    }
}

test ".lfsconfig sets only what git-lfs lets it, and the configuration wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try testSettings("[lfs]\nfetchexclude = mine\n", "[lfs]\nurl = https://from-file/lfs\nfetchexclude = theirs\nconcurrenttransfers = 99\n" ++
        "[remote \"origin\"]\nlfsurl = https://remote-from-file\nurl = https://evil\n[lfs \"https://from-file/\"]\naccess = basic\n[core]\nsshCommand = evil\n");
    defer freeSettings(&t);
    try testing.expectEqualStrings("https://from-file/lfs", (try t.settings.get(a, "lfs.url")).?);
    try testing.expectEqualStrings("mine", (try t.settings.get(a, "lfs.fetchexclude")).?);
    try testing.expectEqual(@as(i64, 8), t.settings.getInt("lfs.concurrenttransfers", 8));
    try testing.expect((try t.settings.get(a, "remote.origin.url")) == null);
    try testing.expectEqualStrings("https://remote-from-file", (try t.settings.get(a, "remote.origin.lfsurl")).?);
    try testing.expect((try t.settings.get(a, "core.sshcommand")) == null);
    try testing.expectEqualStrings("basic", (try t.settings.urlGet(a, "lfs", "https://from-file/lfs", "access")).?);
}

test "URL-scoped settings match as git-lfs matches them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try testSettings(
        \\[lfs]
        \\    locksverify = default
        \\[lfs "https://git.example.com"]
        \\    locksverify = host
        \\[lfs "https://git.example.com/org"]
        \\    locksverify = org
        \\[lfs "https://git.example.com/org/repo"]
        \\    locksverify = repo
        \\[lfs "https://*.example.com"]
        \\    locksverify = wildcard
        \\[lfs "https://ada@git.example.com/org"]
        \\    locksverify = ada
        \\
    , null);
    defer freeSettings(&t);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "https://git.example.com/org/repo.git/info/lfs", "repo" },
        .{ "https://git.example.com/org/other.git/info/lfs", "org" },
        .{ "https://ada@git.example.com/org/other.git/info/lfs", "ada" },
        .{ "https://git.example.com/elsewhere", "host" },
        .{ "https://lfs.example.com/x", "wildcard" },
        .{ "https://git.example.com:8443/org", "default" },
        .{ "http://git.example.com/org", "default" },
    }) |case| {
        try testing.expectEqualStrings(case[1], (try t.settings.urlGet(a, "lfs", case[0], "locksverify")).?);
    }

    // A section with more in its name before the URL, as
    // `lfs.transfer.<url>.httpDownloadEncoding`.
    var u = try testSettings(
        \\[lfs "transfer"]
        \\    httpDownloadEncoding = gzip
        \\[lfs "transfer.https://git.example.com/org"]
        \\    httpDownloadEncoding = zstd
        \\[lfs "https://git.example.com/org"]
        \\    httpDownloadEncoding = not this
        \\
    , null);
    defer freeSettings(&u);
    try testing.expectEqualStrings("zstd", (try u.settings.urlGet(a, "lfs.transfer", "https://git.example.com/org/repo", "httpdownloadencoding")).?);
    try testing.expectEqualStrings("gzip", (try u.settings.urlGet(a, "lfs.transfer", "https://elsewhere.example.com/x", "httpdownloadencoding")).?);
}

test "ssh is started as git-lfs starts it for git-lfs-authenticate" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try testSettings("", null);
    defer freeSettings(&t);
    const ssh: Endpoint.Ssh = .{ .user_and_host = "git@host", .port = "2222", .path = "/org/repo.git" };

    var inv = try sshArguments(a, &env, &t.settings, ssh, .download);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "ssh", "-p", "2222", "git@host", "git-lfs-authenticate /org/repo.git download" }), inv.argv);
    try testing.expect(!inv.shell);

    try env.put("GIT_SSH", "/usr/bin/plink.exe");
    inv = try sshArguments(a, &env, &t.settings, ssh, .upload);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/usr/bin/plink.exe", "-P", "2222", "git@host", "git-lfs-authenticate /org/repo.git upload" }), inv.argv);

    try env.put("GIT_SSH_COMMAND", "ssh -i key");
    inv = try sshArguments(a, &env, &t.settings, .{ .user_and_host = "-oProxyCommand=x", .path = "r" }, .upload);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "ssh -i key", "--", "-oProxyCommand=x", "git-lfs-authenticate r upload" }), inv.argv);
    try testing.expect(inv.shell);
}

test "a remote's path is one word of the command ssh is given, whatever it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "/org/repo.git", "/org/repo.git" },
        .{ "~ada/a_b-c+d.git", "~ada/a_b-c+d.git" },
        .{ "", "''" },
        .{ "/caf\u{e9}/r", "'/caf\u{e9}/r'" },
        .{ "=r", "'=r'" },
        .{ "/my games/r.git", "'/my games/r.git'" },
        .{ "/it's!", "'/it'\\''s'\\!''" },
        .{ "/r;x", "'/r;x'" },
        .{ "/$(x)`y`", "'/$(x)`y`'" },
        .{ "/a\nb", "'/a\nb'" },
        .{ "/a*?[b]&|<>\"\\#", "'/a*?[b]&|<>\"\\#'" },
    }) |case| {
        const want = try a.print("git-lfs-transfer {s} upload", .{case[1]});
        try testing.expectEqualStrings(want, try remoteCommand(a, "git-lfs-transfer", case[0], .upload));
    }
    for ([_][]const u8{ "-x", "--root=/", "/a\x00b" }) |path| {
        try testing.expectError(error.MalformedUrl, remoteCommand(a, "git-lfs-transfer", path, .upload));
    }

    // The path of an `ssh://` URL is decoded before it is written.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var t = try testSettings("[remote \"origin\"]\n\turl = \"ssh://git@host/a%20b;c.git\"\n", null);
    defer freeSettings(&t);
    const e = try findEndpoint(a, &t.settings, "origin", .download, .{});
    const inv = try sshArguments(a, &env, &t.settings, e.ssh.?, .download);
    try testing.expectEqualStrings("git-lfs-authenticate '/a b;c.git' download", inv.argv[inv.argv.len - 1]);
}

test "git-lfs-authenticate's answer is read, and a header with a line break is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const auth = try parseAuthenticate(a, .init("{\"href\":\"https://lfs.example.com/r\",\"header\":{\"Authorization\":\"RemoteAuth abc\"},\"expires_in\":3600}"));
    try testing.expectEqualStrings("https://lfs.example.com/r", auth.href.?);
    try testing.expectEqualStrings("RemoteAuth abc", auth.headers[0].value);
    try testing.expectError(error.InvalidHttpHeader, parseAuthenticate(a, .init("{\"header\":{\"X\":\"a\\r\\nInjected: 1\"}}")));
    try testing.expectError(error.MalformedResponse, parseAuthenticate(a, .init("not json")));
}

test "fuzz: any answer from git-lfs-authenticate is read or refused by name" {
    try shakedown.check(testing.allocator, {}, fuzzAuthenticate, .{});
}

fn fuzzAuthenticate(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [512]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const auth = parseAuthenticate(arena_state.allocator(), .init(scratch[0..n])) catch |err| switch (err) {
        error.MalformedResponse, error.InvalidHttpHeader => return,
        else => return err,
    };
    for (auth.headers) |h| try checkHeader(h.name, h.value);
}

test "FETCH_HEAD's first line names the URL as git-lfs's pattern reads it" {
    const oid = "0123456789abcdef0123456789abcdef01234567";
    try testing.expectEqualStrings("https://git.example.com/r.git", fetchHeadUrl(oid ++ "\t\tbranch 'main' of https://git.example.com/r.git\n").?);
    try testing.expectEqualStrings("/srv/repo", fetchHeadUrl(oid ++ "\tnot-for-merge\ttag 'v1' of /srv/repo\n").?);
    try testing.expectEqualStrings("host:path", fetchHeadUrl(oid ++ "\t\t'HEAD' of host:path").?);
    try testing.expect(fetchHeadUrl(oid ++ "\t\tbranch 'main' of https://x/a b\n") == null);
    try testing.expect(fetchHeadUrl("xyz\t\tbranch 'main' of https://x\n") == null);
    try testing.expect(fetchHeadUrl("") == null);
}

test "git-lfs's timeouts are read as git-lfs reads them: 30 seconds unless set, the activity one by host under https" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { text: []const u8, url: []const u8, connect: i64, handshake: i64, activity: ?i64 };
    for ([_]Case{
        .{ .text = "", .url = "https://h/x", .connect = 30, .handshake = 30, .activity = 30 },
        .{ .text = "[lfs]\n\tdialtimeout = 0\n\ttlstimeout = 5\n\tactivitytimeout = 0\n", .url = "https://h/x", .connect = 30, .handshake = 5, .activity = null },
        .{ .text = "[lfs]\n\tdialtimeout = 7\n\tactivitytimeout = soon\n", .url = "http://h/x", .connect = 7, .handshake = 30, .activity = null },
        // The host's own, found under https:// even for an http URL.
        .{ .text = "[lfs]\n\tactivitytimeout = 9\n[lfs \"https://h\"]\n\tactivitytimeout = 3\n", .url = "http://h/x", .connect = 30, .handshake = 30, .activity = 3 },
        .{ .text = "[lfs \"https://other\"]\n\tactivitytimeout = 3\n", .url = "https://h/x", .connect = 30, .handshake = 30, .activity = 30 },
    }) |case| {
        var t = try testSettings(case.text, null);
        defer freeSettings(&t);
        const timeouts = try timeoutsFor(&t.settings, a, try url_mod.Url.parse(case.url));
        try testing.expectEqual(seconds(case.connect), timeouts.connect.?);
        try testing.expectEqual(seconds(case.handshake), timeouts.handshake.?);
        if (case.activity) |secs| try testing.expectEqual(seconds(secs), timeouts.activity.?) else try testing.expectEqual(@as(?Io.Duration, null), timeouts.activity);
    }
}

test "Retry-After is a number of seconds, or a date counted from the time the caller gives" {
    const at = gitdate.timestamp;
    try testing.expectEqual(@as(i64, 120), parseRetryAfter(" 120 ", null).?.toSeconds());
    try testing.expectEqual(@as(i64, 1 << 32), parseRetryAfter("4294967296", null).?.toSeconds());
    try testing.expectEqual(@as(i96, std.math.maxInt(u64)) * std.time.ns_per_s, parseRetryAfter("18446744073709551615", null).?.toNanoseconds());
    try testing.expectEqual(@as(?Io.Duration, null), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", null));
    try testing.expectEqual(@as(i64, 23), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", at(784111777 - 23)).?.toSeconds());
    try testing.expectEqual(@as(i64, 0), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", at(784111777 + 60)).?.toSeconds());
    try testing.expectEqual(@as(?Io.Duration, null), parseRetryAfter("soon", .zero));
    // An expiry wins by `in` over `at`, and five seconds' margin is kept.
    try testing.expect(expiresWithin(at(1000), 4, .{}, 5));
    try testing.expect(!expiresWithin(at(1000), 5, .{ .unix = 0 }, 5));
    try testing.expect(expiresWithin(at(1000), 0, .{ .unix = 1004 }, 5));
    try testing.expect(!expiresWithin(at(1000), 0, .{ .unix = 1005 }, 5));
    try testing.expect(expiresWithin(at(1000), 0, .{ .unix = 1004, .nanos = 999_999_999 }, 5));
    try testing.expect(!expiresWithin(at(1000), 0, .{}, 5));
    // Seconds taken to nanoseconds wrap as Go's multiplication does:
    // 2^55 seconds is no time at all, so `at` decides; 2^63 / 10^9 + 1
    // seconds wraps negative, which has expired.
    try testing.expect(!expiresWithin(at(1000), 1 << 55, .{}, 5));
    try testing.expect(expiresWithin(at(1000), 9_223_372_037, .{}, 5));
}

test "LFS proxy parsing preserves allocation resource failures" {
    var client: Client = undefined;
    client.said = .init(.{});
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, client.useProxy(failing.allocator(), testing.io, "http://pro%78y:3128"));
}

test "LFS accepts each SOCKS proxy scheme and decodes its credentials" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var client: Client = undefined;
    client.said = .init(.{});
    for ([_][]const u8{ "socks4", "socks4a", "socks5", "socks5h" }) |scheme| {
        const text = try arena.allocator().print("{s}://us%65r:p%40ss@127.0.0.1", .{scheme});
        const proxy = try client.useProxy(arena.allocator(), testing.io, text);
        try testing.expectEqual(@as(u16, 1080), proxy.port);
        try testing.expectEqualStrings("user", proxy.credential.?.user);
        try testing.expectEqualStrings("p@ss", proxy.credential.?.password);
    }
}

test "learned LFS policy writes the shared source without replacing worktree configuration" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        repo.deinit(io);
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = ".git/config",
        .data = "[core]\nrepositoryformatversion = 1\n[extensions]\nworktreeConfig = true\n[fixture]\nshared = kept\n",
    });
    const worktree = "[fixture]\nworktree = untouched\n";
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config.worktree", .data = worktree });
    var repo = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer repo.deinit(io);
    const settings: Settings = .{ .gpa = gpa, .config = repo.configuration() };
    var client = try Client.open(gpa, io, &settings, .{ .remote = "origin", .where = .{}, .reach = .{ .means = .none } });
    defer client.deinit(io);
    try client.learnLocksVerify(io, "https://example.com/project", false);
    try client.remember(io, &repo);
    var shared = try Config.openFile(gpa, io, .{ .dir = .of(repo.commonDirectory()), .sub_path = "config" }, .{ .level = .local });
    defer shared.deinit();
    try testing.expect(shared.get("fixture.shared") != null);
    try testing.expectEqualStrings("kept", shared.get("fixture.shared").?);
    try testing.expectEqualStrings("false", shared.get("lfs.https://example.com/project.locksverify").?);
    const after = try repo.commonDirectory().readFileAlloc(io, "config.worktree", gpa, .limited(4096));
    defer gpa.free(after);
    try testing.expectEqualStrings(worktree, after);
    _ = try repo.refreshConfig(io, .{});
    try testing.expectEqualStrings("untouched", repo.configuration().get("fixture.worktree").?);
}

/// An answer whose body is `encoded`, one zstd frame, over no network.
const ZstdAnswer = struct {
    raw: Io.Reader,
    exchange: Exchange,

    fn init(gpa: Allocator, encoded: []const u8) ZstdAnswer {
        return .{ .raw = .fixed(encoded), .exchange = .{ .client = undefined, .engine = &fixed, .arena = .init(gpa) } };
    }

    fn deinit(z: *ZstdAnswer) void {
        z.exchange.arena.deinit();
        z.* = undefined;
    }

    const fixed: Engine = engine: {
        var e = uplink_engine;
        e.decoded = decoded;
        e.failure = failure;
        break :engine e;
    };

    fn decoded(ex: *Exchange, _: Io, most: aegis.units.Bytes(u64)) Error!*Io.Reader {
        const z: *ZstdAnswer = @fieldParentPtr("exchange", ex);
        return ex.decode(&z.raw, .zstd, most);
    }

    fn failure(_: *const Exchange) ?anyerror {
        return null;
    }

    /// `text`, under 256 bytes, as one frame of one raw block that declares
    /// a window of `window_log` bits, or its size where that is null.
    fn frame(comptime text: []const u8, window_log: ?u6) [9 + text.len]u8 {
        const block: u24 = (text.len << 3) | 1;
        const shape: [2]u8 = if (window_log) |log| .{ 0x00, @as(u8, log - 10) << 3 } else .{ 0x20, text.len };
        return .{ 0x28, 0xb5, 0x2f, 0xfd } ++ shape ++ [3]u8{ @truncate(block), @truncate(block >> 8), @truncate(block >> 16) } ++ text[0..text.len].*;
    }
};

test "an answer whose reading ends for want of memory is said to be that" {
    const Starved = struct {
        var reader: Io.Reader = .failing;
        const engine: Engine = engine: {
            var e = uplink_engine;
            e.decoded = decoded;
            e.failure = failure;
            break :engine e;
        };
        fn decoded(_: *Exchange, _: Io, _: aegis.units.Bytes(u64)) Error!*Io.Reader {
            return &reader;
        }
        fn failure(_: *const Exchange) ?anyerror {
            return error.OutOfMemory;
        }
    };
    var exchange: Exchange = .{ .client = undefined, .engine = &Starved.engine, .arena = .init(testing.allocator) };
    defer exchange.arena.deinit();
    try expect.failure(error.OutOfMemory, exchange.readAll(testing.io, 16));
}

test "a zstd answer is read to its limit, and takes memory for that and not for the window it asks for" {
    const io = testing.io;
    const said = "a reason, said in zstd";
    // git-lfs's widest window, and none: the frame then states its size.
    for ([_]?u6{ 29, null }) |window_log| {
        const encoded = ZstdAnswer.frame(said, window_log);
        for ([_]usize{ said.len - 1, said.len, 4096 }) |limit| {
            errdefer std.debug.print("window {?d}, limit {d}\n", .{ window_log, limit });
            var counting: shakedown.alloc.Counting = .init(testing.allocator);
            var answer: ZstdAnswer = .init(counting.allocator(), &encoded);
            defer answer.deinit();
            const read = answer.exchange.readAll(io, limit);
            if (limit < said.len) {
                try expect.failure(error.StreamTooLong, read);
                try testing.expect(answer.exchange.isTooLong());
            } else {
                try testing.expectEqualStrings(said, (try read).readForParse());
                try testing.expect(!answer.exchange.isTooLong());
            }
            // A block, the reader's own buffer and what is read; the arena
            // rounds up by half at most.
            try testing.expect(counting.peak_bytes < 2 * ((1 << 17) + 4096 + 4096));
        }
    }
    // Past git-lfs's widest it is refused, however little is taken.
    const wide = ZstdAnswer.frame(said, 30);
    var answer: ZstdAnswer = .init(testing.allocator, &wide);
    defer answer.deinit();
    try expect.failure(error.LfsZstdWindowTooLarge, answer.exchange.readAll(io, 4096));
}
