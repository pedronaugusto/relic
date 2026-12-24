//! Signatures against git's, in both directions, with real keys.
//!
//! The keys are made for each test in its own temporary directory: an SSH
//! key by `ssh-keygen`, and an OpenPGP key by `gpg` in a `GNUPGHOME` of its
//! own, short enough for Unix sockets (`testgit.GnupgHome`). The environment every program runs in is built from nothing but
//! `PATH` and that directory, so neither the person's `~/.gnupg` nor
//! `~/.ssh` nor any agent they run is reached. A machine without the
//! program skips the test.
//!
//! What is proven: git's `verify-commit` and `verify-tag`, and its `%G?`,
//! accept what is signed here; and the verdicts read here from git's
//! signatures, and from a tampered object and an unknown key, are the
//! letters git prints for them.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("../testing/git.zig");
const signing = @import("signing.zig");
const object = @import("object.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const commit_mod = @import("../commit/commit.zig");
const archive_mod = @import("../archive.zig");
const program = @import("../process.zig").program;
const merging = @import("../commit/merging.zig");
const sequencer = @import("../commit/sequencer.zig");
const rebase = @import("../rebase/rebase.zig");
const refs_filter = @import("../pretty/refs.zig");
const pretty = @import("../pretty/pretty.zig");
const pretty_log = @import("../pretty/log.zig");
const Repository = repo_mod.Repository;
const Oid = hash.Oid;

const who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = 1_700_000_000,
    .offset_minutes = 0,
};

/// A repository with a key, and the environment its programs run in.
const Keyed = struct {
    gpa: Allocator,
    repo: testgit.Repo,
    environ: std.process.Environ.Map,
    /// The absolute path of the directory the keys are in.
    home: []const u8,
    /// gpg's home, short enough for its sockets: see `testgit.GnupgHome`.
    gnupg: testgit.GnupgHome,
    format: signing.Format,

    fn create(gpa: Allocator, io: Io, format: signing.Format, init_args: []const []const u8) !*Keyed {
        const k = try gpa.create(Keyed);
        errdefer gpa.destroy(k);
        k.gpa = gpa;
        k.format = format;
        k.repo = try testgit.Repo.init(gpa, io, init_args);
        errdefer k.repo.deinit();
        try k.repo.dir.createDir(io, "keys", .default_dir);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const top = buf[0..try k.repo.dir.realPath(io, &buf)];
        k.home = try std.Io.Dir.path.join(gpa, &.{ top, "keys" });
        errdefer gpa.free(k.home);

        // Nothing from this process's environment but `PATH`, isolated as
        // the harness isolates git: no agent, no home, no system or global
        // configuration and no `GNUPGHOME` of the person's. The keys' own
        // home is added after, since `isolate` takes every `GIT_*` and
        // `GNUPGHOME` out.
        k.environ = .init(gpa);
        errdefer k.environ.deinit();
        const path = try testgit.searchPath(gpa);
        defer gpa.free(path);
        try k.environ.put("PATH", path);
        try testgit.keepSystemVariables(gpa, &k.environ);
        try testgit.isolate(&k.environ, k.home);
        try k.environ.put("TMPDIR", k.home);
        k.gnupg = try .init(gpa, io);
        errdefer k.gnupg.deinit(io);
        try k.environ.put("GNUPGHOME", k.gnupg.environValue());
        try k.environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
        try k.environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
        k.repo.environ = &k.environ;
        return k;
    }

    fn destroy(k: *Keyed, io: Io) void {
        if (k.format != .ssh) {
            // The daemons gpg started for this home go with it: the agent,
            // and keyboxd or dirmngr on a GnuPG that starts them.
            _ = k.run(io, &.{ "gpgconf", "--kill", "all" }) catch {};
        }
        k.gnupg.deinit(io);
        k.repo.deinit();
        k.environ.deinit();
        const gpa = k.gpa;
        gpa.free(k.home);
        k.* = undefined;
        gpa.destroy(k);
    }

    /// Run a program in the keyed environment; `error.SkipZigTest` when it
    /// is not installed, unless the run says the signers must be there
    /// (`testgit.signersRequired`).
    fn run(k: *Keyed, io: Io, argv: []const []const u8) ![]u8 {
        const result = testgit.run(k.gpa, io, .{
            .argv = argv,
            .cwd = .{ .dir = k.repo.dir },
            .environ_map = &k.environ,
        }) catch |err| switch (err) {
            error.FileNotFound => return if (testgit.signersRequired()) error.SignerMissing else error.SkipZigTest,
            else => |e| return e,
        };
        defer k.gpa.free(result.stderr);
        switch (result.term) {
            .exited => |code| if (code == 0) return result.stdout,
            else => {},
        }
        std.debug.print("{s} failed:\n{s}\n", .{ argv[0], result.stderr });
        k.gpa.free(result.stdout);
        return error.ProgramFailed;
    }

    fn config(k: *Keyed, io: Io, name: []const u8, value: []const u8) !void {
        try k.repo.setConfig(io, name, value);
    }

    /// Make a key and point the repository at it.
    fn makeKey(k: *Keyed, io: Io) !void {
        switch (k.format) {
            .ssh => {
                const key = try std.Io.Dir.path.join(k.gpa, &.{ k.home, "id" });
                defer k.gpa.free(key);
                k.gpa.free(try k.run(io, &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fixture", "-f", key }));
                const public = try k.repo.readFile(io, "keys/id.pub");
                defer k.gpa.free(public);
                const allowed = try k.gpa.print("fixture@example.com namespaces=\"git\" {s}", .{public});
                defer k.gpa.free(allowed);
                try k.repo.writeFile(io, "keys/allowed", allowed);
                const allowed_path = try std.Io.Dir.path.join(k.gpa, &.{ k.home, "allowed" });
                defer k.gpa.free(allowed_path);
                try k.config(io, "gpg.format", "ssh");
                try k.config(io, "user.signingKey", key);
                try k.config(io, "gpg.ssh.allowedSignersFile", allowed_path);
            },
            .openpgp => {
                k.gpa.free(try k.run(io, &.{
                    "gpg",                  "--batch",                       "--quiet", "--passphrase", "",
                    "--quick-generate-key", "Fixture <fixture@example.com>", "ed25519", "sign",         "never",
                }));
            },
            .x509 => unreachable,
        }
        try k.config(io, "commit.gpgSign", "true");
        try k.config(io, "tag.gpgSign", "true");
    }

    fn open(k: *Keyed, io: Io) !Repository {
        return Repository.open(k.gpa, io, k.repo.dir, .{});
    }

    fn programs(k: *Keyed) program.Programs {
        return .{ .environ = &k.environ };
    }

    fn letter(k: *Keyed, io: Io, rev: []const u8) !u8 {
        const out = try k.repo.line(io, &.{ "log", "-1", "--format=%G?", rev });
        defer k.gpa.free(out);
        return out[0];
    }
};

fn relicCommit(k: *Keyed, io: Io, tree_from: []const u8) !Oid {
    var repo = try k.open(io);
    defer repo.deinit(io);
    const tree_text = try k.repo.line(io, &.{ "rev-parse", tree_from });
    defer k.gpa.free(tree_text);
    return repo.writeCommit(io, .{
        .tree = try Oid.parse(repo.objectFormat(), tree_text),
        .author = who,
        .committer = who,
        .message = "signed here\n",
        .signing = .{ .programs = k.programs() },
    }, .{});
}

fn verifyHere(k: *Keyed, io: Io, rev: []const u8, tag: bool) !signing.Verdict {
    var repo = try k.open(io);
    defer repo.deinit(io);
    const text = try k.repo.line(io, &.{ "rev-parse", rev });
    defer k.gpa.free(text);
    const found = try repo.objectDatabase().read(io, try Oid.parse(repo.objectFormat(), text));
    defer k.gpa.free(found.bytes);
    var signer = try signing.Signer.init(k.gpa, io, repo.configuration(), repo.topDirectory(), k.programs());
    defer signer.deinit();
    return if (tag)
        signing.verifyTag(io, &signer, found.bytes)
    else
        signing.verifyCommit(io, &signer, repo.objectFormat(), found.bytes);
}

fn bothWays(format: signing.Format, init_args: []const []const u8) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, format, init_args);
    defer k.destroy(io);
    try k.makeKey(io);

    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    // The fixture settings turn signing off for git; these turn it on.
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed by git" });

    // git accepts what is signed here.
    const mine = try relicCommit(k, io, "HEAD^{tree}");
    var hex: [hash.max_hex_len]u8 = undefined;
    const mine_hex = mine.hex(&hex);
    try k.repo.exec(io, &.{ "verify-commit", mine_hex });
    try expect.equal(@as(u8, 'G'), try k.letter(io, mine_hex));
    const raw = try k.repo.run(io, &.{ "cat-file", "commit", mine_hex });
    defer gpa.free(raw);

    // And this accepts what git signed, with git's letter.
    var theirs = try verifyHere(k, io, "HEAD", false);
    defer theirs.deinit();
    try expect.equal(try k.letter(io, "HEAD"), theirs.letter());
    try testing.expect(theirs.verified(.undefined));
    var own = try verifyHere(k, io, mine_hex, false);
    defer own.deinit();
    try expect.equal(@as(u8, 'G'), own.letter());

    // Tags, both ways.
    {
        var repo = try k.open(io);
        defer repo.deinit(io);
        const tag = try repo.writeTag(io, .{
            .target = mine,
            .target_type = .commit,
            .name = "v-relic",
            .tagger = who,
            .message = "tagged here\n",
        }, .{ .signing = .{ .programs = k.programs() }, .diagnostics = null });
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/tags/v-relic", .{ .direct = tag });
        try tx.commit(io, null);
    }
    try k.repo.exec(io, &.{ "verify-tag", "v-relic" });
    try k.repo.exec(io, &.{ "-c", "tag.gpgSign=true", "tag", "-m", "tagged by git", "v-git" });
    var tagged = try verifyHere(k, io, "v-git", true);
    defer tagged.deinit();
    try expect.equal(@as(u8, 'G'), tagged.letter());
    try testing.expect(tagged.verified(.undefined));

    // A tampered commit is bad to both.
    const tampered_bytes = try std.mem.replaceOwned(u8, gpa, raw, "signed here", "signed HERE");
    defer gpa.free(tampered_bytes);
    try k.repo.writeFile(io, "keys/tampered", tampered_bytes);
    const tampered = try k.repo.line(io, &.{ "hash-object", "-w", "-t", "commit", "--literally", "keys/tampered" });
    defer gpa.free(tampered);
    var bad = try verifyHere(k, io, tampered, false);
    defer bad.deinit();
    try expect.equal(try k.letter(io, tampered), bad.letter());
    try expect.equal(@as(u8, 'B'), bad.letter());
    try testing.expect(!bad.verified(.undefined));
}

test "ssh signatures made here verify in git, and git's verify here" {
    try bothWays(.ssh, &.{});
}

test "ssh signatures in a SHA-256 repository ride in gpgsig-sha256" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{"--object-format=sha256"});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    const tree = try k.repo.line(io, &.{"write-tree"});
    defer gpa.free(tree);
    const mine = try relicCommit(k, io, tree);
    var hex: [hash.max_hex_len]u8 = undefined;
    try k.repo.exec(io, &.{ "verify-commit", mine.hex(&hex) });
    const raw = try k.repo.run(io, &.{ "cat-file", "commit", mine.hex(&hex) });
    defer gpa.free(raw);
    try testing.expect(std.mem.find(u8, raw, "\ngpgsig-sha256 -----BEGIN SSH SIGNATURE-----\n") != null);
}

test "export-subst's signature placeholders check the commit as git archive does" {
    const gpa = testing.allocator;
    const io = testing.io;
    // Git 2.41 initializes signature configuration on demand; older
    // archive commands do not load SSH's allowed signers and can crash.
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, ".gitattributes", "subst.txt export-subst\n");
    try k.repo.writeFile(io, "subst.txt", "$Format:%G?|%GS|%GK|%GF|%GP|%GT|%GG$\n");
    try k.repo.exec(io, &.{ "add", "-A" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed by git" });
    const theirs = try k.repo.run(io, &.{ "archive", "HEAD" });
    defer gpa.free(theirs);
    var repo = try k.open(io);
    defer repo.deinit(io);
    const text = try k.repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(text);
    const head = try Oid.parse(repo.objectFormat(), text);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = head }, .{ .grants = .{ .programs = k.programs(), .hooks = null, .filters = .configured } });
    try expect.equalSlices(u8, theirs, out.written());
    // without the programs, a signed commit's signature cannot be checked
    var none: Io.Writer.Allocating = .init(gpa);
    defer none.deinit();
    try expect.failure(error.SignatureNeedsSigner, archive_mod.archive(gpa, io, &none.writer, .{ .repo = &repo, .treeish = head }, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "openpgp signatures made here verify in git, and git's verify here" {
    try bothWays(.openpgp, &.{});
}

test "a key no allowed signer names is untrusted to both, and not verified" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed" });
    // Only someone else's key is allowed now.
    const other = try std.Io.Dir.path.join(gpa, &.{ k.home, "other" });
    defer gpa.free(other);
    gpa.free(try k.run(io, &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "other", "-f", other }));
    const public = try k.repo.readFile(io, "keys/other.pub");
    defer gpa.free(public);
    const allowed = try gpa.print("someone@example.com {s}", .{public});
    defer gpa.free(allowed);
    try k.repo.writeFile(io, "keys/allowed", allowed);
    var verdict = try verifyHere(k, io, "HEAD", false);
    defer verdict.deinit();
    try expect.equal(try k.letter(io, "HEAD"), verdict.letter());
    try expect.equal(@as(u8, 'U'), verdict.letter());
    try testing.expect(!verdict.verified(.undefined));
    k.repo.report_failures = false;
    try expect.failure(error.GitFailed, k.repo.exec(io, &.{ "verify-commit", "HEAD" }));
}

test "signing configured with no programs is refused by name, never written unsigned" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    try fixture.setConfig(io, "commit.gpgSign", "true");
    try fixture.setConfig(io, "tag.forceSignAnnotated", "true");
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    const empty = hash.Hasher.object(.sha1, "tree", "");
    try expect.failure(error.SigningRequiresPrograms, repo.writeCommit(io, .{
        .tree = empty,
        .author = who,
        .committer = who,
        .message = "m\n",
    }, .{ .diagnostics = &diagnostic }));
    try testing.expectEqualStrings("commit.gpgSign", diagnostic.unsupported_setting);
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, .{
        .target = empty,
        .target_type = .tree,
        .name = "t",
        .tagger = who,
        .message = "m\n",
    }, .{ .diagnostics = &diagnostic }));
    // Asked not to sign, it writes what it was asked to.
    _ = try repo.writeCommit(io, .{
        .tree = empty,
        .author = who,
        .committer = who,
        .message = "m\n",
        .signing = .{ .sign = .never, .programs = null },
    }, .{ .diagnostics = &diagnostic });
}

test "a signing setting git dies on is refused wherever it stands, a good one after it or not" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { config: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .config = "[gpg]\n\tformat = pgp\n\tformat = openpgp\n", .err = error.UnknownSignatureFormat },
        .{ .config = "[gpg]\n\tformat\n", .err = error.MissingSigningValue },
        .{ .config = "[gpg]\n\tminTrustLevel = total\n\tminTrustLevel = full\n", .err = error.UnknownTrustLevel },
        .{ .config = "[user]\n\tsigningKey\n\tsigningKey = ABCD\n", .err = error.MissingSigningValue },
        .{ .config = "[gpg \"ssh\"]\n\tprogram\n", .err = error.MissingSigningValue },
    };
    for (cases) |case| {
        var fixture = try testgit.Repo.init(gpa, io, &.{});
        defer fixture.deinit();
        const config = try fixture.readFile(io, ".git/config");
        defer gpa.free(config);
        const text = try std.mem.concat(gpa, u8, &.{ config, case.config });
        defer gpa.free(text);
        try fixture.writeFile(io, ".git/config", text);
        fixture.report_failures = false;
        var theirs = try fixture.capture(io, &.{ "commit", "-q", "-S", "--allow-empty", "-m", "m" });
        defer theirs.deinit(gpa);
        errdefer std.debug.print("{s}: git {d}: {s}\n", .{ case.config, theirs.code, theirs.stderr });
        try testing.expect(theirs.code != 0);
        var repo = try Repository.open(gpa, io, fixture.dir, .{});
        defer repo.deinit(io);
        var environ: std.process.Environ.Map = .init(gpa);
        defer environ.deinit();
        try expect.failure(case.err, signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), .{ .environ = &environ }));
    }
    // The last good value decides, a lower-case trust level included.
    var config = try @import("../config/config.zig").Config.parseText(gpa, "[gpg]\n\tformat = x509\n\tformat = ssh\n\tminTrustLevel = marginal\n[gpg \"ssh\"]\n\tprogram = /a/ssh-keygen\n[user]\n\tsigningKey = ~/key\n", .local);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var signer = try signing.Signer.init(gpa, io, &config, Io.Dir.cwd(), .{ .environ = &environ });
    defer signer.deinit();
    try expect.equal(signing.Format.ssh, signer.format);
    try testing.expectEqualStrings("/a/ssh-keygen", signer.program);
    // kept as written; an SSH key file's `~` is expanded as it is signed with
    try testing.expectEqualStrings("~/key", signer.signing_key.?);
}

test "the commit porcelain signs as commit.gpgSign says" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    var repo = try k.open(io);
    defer repo.deinit(io);
    try expect.failure(error.SigningRequiresPrograms, commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "m" }, .{ .grants = .none }));
    _ = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "m" }, .{ .signing = .{ .programs = k.programs() }, .grants = .none });
    try k.repo.exec(io, &.{ "verify-commit", "HEAD" });
}

test "a signing program is one path, spaces and all, as git runs it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    // A native wrapper in a directory whose name a shell would split in two.
    try testgit.fixtureHook(gpa, io, k.repo.dir, "keys/my tools/keygen", "signing_wrapper", "");
    const wrapper = try std.Io.Dir.path.join(gpa, &.{ k.home, "my tools", if (builtin.target.os.tag == .windows) "keygen.exe" else "keygen" });
    defer gpa.free(wrapper);
    try k.config(io, "gpg.ssh.program", wrapper);

    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed by git" });
    const mine = try relicCommit(k, io, "HEAD^{tree}");
    var hex: [hash.max_hex_len]u8 = undefined;
    try k.repo.exec(io, &.{ "verify-commit", mine.hex(&hex) });
    var theirs = try verifyHere(k, io, "HEAD", false);
    defer theirs.deinit();
    try expect.equal(@as(u8, 'G'), theirs.letter());

    // git signed, git verified, relic signed and relic verified, each through
    // the wrapper.
    const log = try k.repo.readFile(io, "keys/my tools/log");
    defer gpa.free(log);
    try testing.expect(std.mem.count(u8, log, "used\n") >= 4);
}

test "a signature verifies through its own format's program, a relative revocation file and a relative TMPDIR, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try testgit.fixtureHook(gpa, io, k.repo.dir, "keys/tools/keygen", "signing_wrapper", "");
    const wrapper = try std.Io.Dir.path.join(gpa, &.{ k.home, "tools", if (builtin.target.os.tag == .windows) "keygen.exe" else "keygen" });
    defer gpa.free(wrapper);
    try k.config(io, "gpg.ssh.program", wrapper);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed by git" });

    // The repository signs with OpenPGP now; the commit's signature is
    // still ssh's, and is checked through `gpg.ssh.program`.
    try k.config(io, "gpg.format", "openpgp");
    // Relative, as git takes it: not found from here, so not passed.
    try k.config(io, "gpg.ssh.revocationFile", "revoked-keys");
    try expect.equal(@as(u8, 'G'), try k.letter(io, "HEAD"));
    // A temporary directory named from where this process runs.
    if (builtin.target.os.tag != .windows) {
        const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
        defer gpa.free(cwd);
        const relative = try std.Io.Dir.path.relativeAlloc(gpa, cwd, null, cwd, k.home);
        defer gpa.free(relative);
        try k.environ.put("TMPDIR", relative);
    }
    var verdict = try verifyHere(k, io, "HEAD", false);
    defer verdict.deinit();
    try expect.equal(@as(u8, 'G'), verdict.letter());
    const log = try k.repo.readFile(io, "keys/tools/log");
    defer gpa.free(log);
    // git signed, git verified, and relic verified, each through the wrapper.
    try testing.expect(std.mem.count(u8, log, "used\n") >= 3);
}

test "an ssh signature verifies with an ssh-keygen that takes no zone in its verify time, and at the epoch, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed" });
    try k.repo.exec(io, &.{ "branch", "dated" });
    try k.environ.put("GIT_COMMITTER_DATE", "@0 +0000");
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "--allow-empty", "-m", "at the epoch" });

    try testgit.fixtureHook(gpa, io, k.repo.dir, "keys/old/keygen", "signing_wrapper", "before 9.1");
    const wrapper = try std.Io.Dir.path.join(gpa, &.{ k.home, "old", if (builtin.target.os.tag == .windows) "keygen.exe" else "keygen" });
    defer gpa.free(wrapper);
    for ([_]bool{ false, true }) |old| {
        if (old) try k.config(io, "gpg.ssh.program", wrapper);
        for ([_][]const u8{ "dated", "HEAD" }) |rev| {
            var verdict = try verifyHere(k, io, rev, false);
            defer verdict.deinit();
            errdefer std.debug.print("{s}, old {}: {s}\n", .{ rev, old, verdict.output });
            try expect.equal(try k.letter(io, rev), verdict.letter());
            try expect.equal(@as(u8, 'G'), verdict.letter());
            try testing.expect(verdict.verified(.undefined));
        }
    }
    // The wrapper was asked: git's runs and relic's, one of them twice.
    const log = try k.repo.readFile(io, "keys/old/log");
    defer gpa.free(log);
    try testing.expect(std.mem.count(u8, log, "used\n") >= 9);
}

test "history writes leave signing refusals in caller-owned diagnostics" {
    const gpa = testing.allocator;
    const io = testing.io;
    inline for (.{ "commit", "merge", "conclude", "pick", "rebase" }) |operation| {
        var fixture = try testgit.Repo.init(gpa, io, &.{});
        defer fixture.deinit();
        try fixture.exec(io, &.{ "commit", "--allow-empty", "-qm", "base" });
        try fixture.exec(io, &.{ "checkout", "-qb", "topic" });
        try fixture.writeFile(io, "topic", "topic");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-qm", "topic" });
        try fixture.exec(io, &.{ "checkout", "-q", "main" });
        try fixture.writeFile(io, "main", "main");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-qm", "main" });
        if (comptime std.mem.eql(u8, operation, "rebase")) try fixture.exec(io, &.{ "checkout", "-q", "topic" });
        var repo = try Repository.open(gpa, io, fixture.dir, .{});
        defer repo.deinit(io);
        var diagnostic = repo_mod.Diagnostic.init(gpa);
        defer diagnostic.deinit();
        try repo.editConfig(io, &.{.{ .name = "commit.gpgSign", .value = "true" }}, .{});
        if (comptime std.mem.eql(u8, operation, "commit")) {
            var options: commit_mod.Options = .{ .allow_empty = true, .grants = .none };
            options.diagnostics = &diagnostic;
            try expect.failure(error.SigningRequiresPrograms, commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "m" }, options));
        } else if (comptime std.mem.eql(u8, operation, "merge")) {
            var options: merging.Options = .{ .who = who, .grants = .none };
            options.diagnostics = &diagnostic;
            try expect.failure(error.SigningRequiresPrograms, merging.start(gpa, io, &repo, try merging.resolve(gpa, io, &repo, "topic"), options));
        } else if (comptime std.mem.eql(u8, operation, "conclude")) {
            var outcome = try merging.start(gpa, io, &repo, try merging.resolve(gpa, io, &repo, "topic"), .{ .who = who, .commit = false, .grants = .none });
            defer outcome.deinit();
            var options: merging.ConcludeOptions = .{ .who = who, .grants = .none };
            options.diagnostics = &diagnostic;
            try expect.failure(error.SigningRequiresPrograms, merging.conclude(gpa, io, &repo, options));
        } else if (comptime std.mem.eql(u8, operation, "pick")) {
            const target = try merging.resolve(gpa, io, &repo, "topic");
            var options: sequencer.Options = .{ .who = who, .grants = .none };
            options.diagnostics = &diagnostic;
            try expect.failure(error.SigningRequiresPrograms, sequencer.pick(gpa, io, &repo, &.{target.oid}, options));
        } else {
            const target = try merging.resolve(gpa, io, &repo, "main");
            var options: rebase.Options = .{ .who = who, .force = true, .grants = .none };
            options.diagnostics = &diagnostic;
            try expect.failure(error.SigningRequiresPrograms, rebase.start(gpa, io, &repo, target.oid, options));
        }
        try testing.expectEqualStrings("commit.gpgSign", diagnostic.unsupported_setting);
    }
}

test "a failed signing program leaves its stderr after the repository closes" {
    const Output = struct {
        fn stderr(d: *const repo_mod.Diagnostic) []const u8 {
            return d.signing_stderr;
        }
    };
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testgit.fixtureHook(gpa, io, tmp.dir, "failed-signer", "reject", "1\nsigner refused this key\n");
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, if (builtin.target.os.tag == .windows) "failed-signer.exe" else "failed-signer" });
    defer gpa.free(executable);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const programs: program.Programs = .{ .environ = &environ };
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    inline for (.{ "commit", "tag" }) |target| {
        {
            var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
            defer repo.deinit(io);
            try repo.editConfig(io, &.{.{ .name = "gpg.program", .value = executable }}, .{});
            const tree = hash.Hasher.object(.sha1, "tree", "");
            if (comptime std.mem.eql(u8, target, "commit")) {
                try expect.failure(error.SigningFailed, repo.writeCommit(io, .{
                    .tree = tree,
                    .author = who,
                    .committer = who,
                    .message = "m",
                    .signing = .{ .sign = .always, .programs = programs },
                }, .{ .diagnostics = &diagnostic }));
            } else {
                try expect.failure(error.SigningFailed, repo.writeTag(io, .{
                    .target = tree,
                    .target_type = .tree,
                    .name = "t",
                    .tagger = who,
                    .message = "m",
                }, .{ .signing = .{ .sign = .always, .programs = programs }, .diagnostics = &diagnostic }));
            }
        }
        const expected = "signer refused this key\n";
        const stderr = Output.stderr(&diagnostic);
        try testing.expectEqualStrings(expected, stderr[0..@min(stderr.len, expected.len)]);
        try testing.expectEqualStrings("", diagnostic.unsupported_setting);
        // An unrelated failed open clears the previous signer output.
        var not_repo = testing.tmpDir(.{});
        defer not_repo.cleanup();
        try expect.failure(error.NotARepository, Repository.open(gpa, io, not_repo.dir, .{ .discover = false, .diagnostics = &diagnostic }));
        try testing.expectEqualStrings("", Output.stderr(&diagnostic));
        try tmp.dir.deleteTree(io, ".git");
    }
}

test "a history refusal before writing clears an earlier diagnostic" {
    const gpa = testing.allocator;
    const io = testing.io;
    inline for (.{ "commit", "merge", "sequencer", "rebase" }) |operation| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        defer repo.deinit(io);
        try repo.editConfig(io, &.{.{ .name = "commit.gpgSign", .value = "true" }}, .{});
        var diagnostic = repo_mod.Diagnostic.init(gpa);
        defer diagnostic.deinit();
        try expect.failure(error.SigningRequiresPrograms, repo.writeCommit(io, .{
            .tree = hash.Hasher.object(.sha1, "tree", ""),
            .author = who,
            .committer = who,
            .message = "m",
        }, .{ .diagnostics = &diagnostic }));
        diagnostic.signing_stderr = try gpa.dupe(u8, "earlier signer failure");
        if (comptime std.mem.eql(u8, operation, "commit")) {
            try expect.failure(error.NothingToCommit, commit_mod.commit(io, &repo, .{
                .author = who,
                .committer = who,
                .message = "m",
            }, .{ .diagnostics = &diagnostic, .grants = .none }));
        } else if (comptime std.mem.eql(u8, operation, "merge")) {
            try expect.failure(error.NoMergeInProgress, merging.conclude(gpa, io, &repo, .{ .who = who, .diagnostics = &diagnostic, .grants = .none }));
        } else if (comptime std.mem.eql(u8, operation, "sequencer")) {
            try expect.failure(error.NoSequencerInProgress, sequencer.proceed(gpa, io, &repo, .{ .who = who, .diagnostics = &diagnostic, .grants = .none }));
        } else {
            try expect.failure(error.NoRebaseInProgress, rebase.proceed(gpa, io, &repo, .{ .who = who, .diagnostics = &diagnostic, .grants = .none }));
        }
        try testing.expectEqualStrings("", diagnostic.unsupported_setting);
        try testing.expectEqualStrings("", diagnostic.signing_stderr);
    }
}

test "for-each-ref's signature atoms check each commit as git's do" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "commit", "-q", "-m", "signed" });
    try k.repo.exec(io, &.{ "branch", "signed" });
    try k.repo.exec(io, &.{ "commit", "-q", "--no-gpg-sign", "--allow-empty", "-m", "not signed" });
    const format = "%(refname) %(signature:grade) %(signature:signer) %(signature:key) %(signature:fingerprint) %(signature:primarykeyfingerprint) %(signature:trustlevel)|%(signature)|";
    const theirs = try k.repo.run(io, &.{ "for-each-ref", "--format=" ++ format });
    defer gpa.free(theirs);
    var repo = try k.open(io);
    defer repo.deinit(io);
    var signer = try signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), k.programs());
    defer signer.deinit();
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    try refs_filter.listRefs(gpa, io, &ours.writer, &repo, .{ .format = format, .context = .{ .signer = &signer } });
    try testing.expectEqualStrings(theirs, ours.written());
}

/// `git log --show-signature` against `pretty.log.writeEntry`: a signed
/// commit, an unsigned one, and merges of a signed and an unsigned tag,
/// whose mergetags git checks too; in colour and without.
fn logSignatures(format: signing.Format) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, format, &.{});
    defer k.destroy(io);
    try k.makeKey(io);
    try k.repo.writeFile(io, "a.txt", "a\n");
    try k.repo.exec(io, &.{ "add", "a.txt" });
    try k.repo.exec(io, &.{ "-c", "commit.gpgSign=true", "commit", "-q", "-m", "signed" });
    try k.repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try k.repo.writeFile(io, "b.txt", "b\n");
    try k.repo.exec(io, &.{ "add", "b.txt" });
    try k.repo.exec(io, &.{ "commit", "-q", "-m", "unsigned" });
    try k.repo.exec(io, &.{ "-c", "tag.gpgSign=true", "tag", "-s", "-m", "a signed tag", "signed-tag" });
    try k.repo.writeFile(io, "c.txt", "c\n");
    try k.repo.exec(io, &.{ "add", "c.txt" });
    try k.repo.exec(io, &.{ "commit", "-q", "-m", "more" });
    try k.repo.exec(io, &.{ "tag", "--no-sign", "-a", "-m", "a plain tag", "plain-tag" });
    try k.repo.exec(io, &.{ "checkout", "-q", "main" });
    try k.repo.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "merge signed", "signed-tag" });
    try k.repo.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "merge plain", "plain-tag" });

    var repo = try k.open(io);
    defer repo.deinit(io);
    var signer = try signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), k.programs());
    defer signer.deinit();
    const listed = try k.repo.run(io, &.{ "rev-list", "main" });
    defer gpa.free(listed);
    // gpg says it checked its trust database the first time it is asked
    // after a key is made, whoever asks; asked once here, neither log has it.
    gpa.free(try k.repo.run(io, &.{ "verify-commit", "main~2" }));
    for ([_]bool{ false, true }) |in_color| {
        const theirs = try k.repo.run(io, &.{ "log", "--show-signature", "--pretty=medium", "--no-decorate", if (in_color) "--color=always" else "--no-color", "main" });
        defer gpa.free(theirs);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const colors: pretty.Colors = .{};
        var ours: std.Io.Writer.Allocating = .init(arena.allocator());
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        var first = true;
        while (lines.next()) |text| {
            try pretty_log.writeEntry(arena.allocator(), io, &ours.writer, .{ .db = repo.objectDatabase(), .oid = try Oid.parse(.sha1, text) }, .{
                .context = .{ .signer = &signer, .colors = if (in_color) &colors else null },
                .show_signature = true,
                .expand_tabs = 8,
                .after_another = !first,
            });
            first = false;
        }
        testing.expectEqualStrings(theirs, ours.written()) catch |err| {
            std.debug.print("{t}, colour {}\n", .{ format, in_color });
            return err;
        };
    }
}

/// A commit with `value` as its header `name`, after the `committer` line: a
/// signature no key made, so what a program says of it is the test's to
/// choose. Its name, the caller's.
fn commitWith(repo: *testgit.Repo, io: Io, committer: []const u8, name: []const u8, value: []const u8) ![]u8 {
    const gpa = repo.gpa;
    const tree = try repo.line(io, &.{"write-tree"});
    defer gpa.free(tree);
    const folded = try std.mem.replaceOwned(u8, gpa, value, "\n", "\n ");
    defer gpa.free(folded);
    const text = try gpa.print("tree {s}\nauthor A <a@b> 1 +0000\n{s}{s} {s}\n\nmsg\n", .{ tree, committer, name, folded });
    defer gpa.free(text);
    const out = try repo.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--literally", "--stdin" }, text);
    defer gpa.free(out);
    return gpa.dupe(u8, std.mem.trimEnd(u8, out, "\r\n"));
}

const committer_line = "committer C <c@d> 1700000000 +0000\n";
const pgp_signature = "-----BEGIN PGP SIGNATURE-----\nU1NI\n-----END PGP SIGNATURE-----";
const ssh_signature = "-----BEGIN SSH SIGNATURE-----\nU1NI\n-----END SSH SIGNATURE-----";

/// `git log -1 --show-signature --color=always <rev>`, and the same from
/// `pretty.log.writeEntry`.
fn expectSameShown(k: *Keyed, io: Io, rev: []const u8) !void {
    const gpa = k.gpa;
    const theirs = try k.repo.run(io, &.{ "log", "-1", "--show-signature", "--pretty=medium", "--no-decorate", "--color=always", rev });
    defer gpa.free(theirs);
    var repo = try k.open(io);
    defer repo.deinit(io);
    var signer = try signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), k.programs());
    defer signer.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const colors: pretty.Colors = .{};
    var ours: Io.Writer.Allocating = .init(arena.allocator());
    try pretty_log.writeEntry(arena.allocator(), io, &ours.writer, .{ .db = repo.objectDatabase(), .oid = try Oid.parse(.sha1, rev) }, .{
        .context = .{ .signer = &signer, .colors = &colors },
        .show_signature = true,
        .expand_tabs = 8,
    });
    try testing.expectEqualStrings(theirs, ours.written());
}

test "a log shows a signature in the colour of a good one where git verify-commit would succeed, that of a key without trust or an expired one too" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    const rev = try commitWith(&k.repo, io, committer_line, "gpgsig", pgp_signature);
    defer gpa.free(rev);
    const answers = try std.Io.Dir.path.join(gpa, &.{ k.home, if (builtin.target.os.tag == .windows) "gpg.exe" else "gpg" });
    defer gpa.free(answers);
    try k.config(io, "gpg.program", answers);
    try testgit.fixtureHook(gpa, io, k.repo.dir, "keys/gpg", "gpg_answer", "");
    const says = if (builtin.target.os.tag == .windows) "keys/gpg.exe.fixture" else "keys/gpg.fixture";
    for ([_][]const u8{ "undefined", "marginal" }) |minimum| {
        try k.config(io, "gpg.minTrustLevel", minimum);
        for ([_][]const u8{ "GOODSIG", "EXPKEYSIG", "EXPSIG", "REVKEYSIG", "BADSIG" }) |kind| {
            for ([_][]const u8{ "UNDEFINED", "NEVER", "FULLY" }) |trust| {
                const status = try gpa.print("gpg_answer\n\n[GNUPG:] {s} AAAA Ada <a@b>\n[GNUPG:] TRUST_{s} 0 pgp\n", .{ kind, trust });
                defer gpa.free(status);
                try k.repo.writeFile(io, says, status);
                errdefer std.debug.print("{s}, trust {s}, at least {s}\n", .{ kind, trust, minimum });
                try expectSameShown(k, io, rev);
            }
        }
    }
}

test "a signature that cannot be checked ends no log and no listing: each says of it what git's says" {
    const gpa = testing.allocator;
    const io = testing.io;
    var k = try Keyed.create(gpa, io, .ssh, &.{});
    defer k.destroy(io);
    const zero = &@as([40]u8, @splat('0'));
    const tag = "object " ++ zero ++ "\ntype commit\ntag v\n";
    const cases = [_]struct { committer: []const u8 = committer_line, name: []const u8 = "gpgsig", value: []const u8 }{
        // Its program is not there.
        .{ .value = pgp_signature },
        // With no allowed signers, and then with them and no `ssh-keygen`.
        .{ .value = ssh_signature },
        // Nothing says when it was signed.
        .{ .committer = "", .value = pgp_signature },
        .{ .committer = "committer C\n", .value = ssh_signature },
        // The same of the tags a merge records.
        .{ .name = "mergetag", .value = tag ++ "tagger T <t@u> 1 +0000\n\nm\n" ++ pgp_signature },
        .{ .name = "mergetag", .value = tag ++ "tagger T <t@u> 1 +0000\n\nm\n" ++ ssh_signature },
        .{ .name = "mergetag", .value = tag ++ "\nm\n" ++ pgp_signature },
        .{ .name = "mergetag", .value = "no tag\n" ++ pgp_signature },
    };
    var revs: [cases.len][]u8 = undefined;
    var made: usize = 0;
    defer for (revs[0..made]) |rev| gpa.free(rev);
    for (cases, &revs, 0..) |case, *rev, i| {
        rev.* = try commitWith(&k.repo, io, case.committer, case.name, case.value);
        made += 1;
        const branch = try gpa.print("refs/heads/b{d}", .{i});
        defer gpa.free(branch);
        try k.repo.exec(io, &.{ "update-ref", branch, rev.* });
    }
    const gone = try std.Io.Dir.path.join(gpa, &.{ k.home, "gone" });
    defer gpa.free(gone);
    try k.config(io, "gpg.program", gone);
    try k.config(io, "gpg.ssh.program", gone);
    for ([_]bool{ false, true }) |allowed| {
        if (allowed) {
            try k.repo.writeFile(io, "keys/allowed", "");
            const path = try std.Io.Dir.path.join(gpa, &.{ k.home, "allowed" });
            defer gpa.free(path);
            try k.config(io, "gpg.ssh.allowedSignersFile", path);
        }
        var repo = try k.open(io);
        defer repo.deinit(io);
        var signer = try signing.Signer.init(gpa, io, repo.configuration(), repo.topDirectory(), k.programs());
        defer signer.deinit();
        for (revs) |rev| {
            errdefer std.debug.print("{s}, allowed signers {}\n", .{ rev, allowed });
            try expectSameShown(k, io, rev);
            const theirs = try k.repo.run(io, &.{ "log", "-1", "--format=[%G?][%GG][%GS][%GK][%GT]", rev });
            defer gpa.free(theirs);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var ours: std.ArrayList(u8) = .empty;
            try pretty.formatCommit(arena.allocator(), io, .{ .db = repo.objectDatabase(), .oid = try Oid.parse(.sha1, rev), .format = "[%G?][%GG][%GS][%GK][%GT]" }, &ours, .{ .signer = &signer });
            try testing.expectEqualStrings(std.mem.trimEnd(u8, theirs, "\r\n"), ours.items);
        }
        const format = "%(refname) %(signature:grade) %(signature:trustlevel)|%(signature)|";
        const theirs = try k.repo.run(io, &.{ "for-each-ref", "--format=" ++ format });
        defer gpa.free(theirs);
        var ours: Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        try refs_filter.listRefs(gpa, io, &ours.writer, &repo, .{ .format = format, .context = .{ .signer = &signer } });
        try testing.expectEqualStrings(theirs, ours.written());
    }

    // The verdict says why, and never that the signature holds.
    var verdict = try verifyHere(k, io, revs[2], false);
    defer verdict.deinit();
    try testing.expect(verdict.unchecked.? == error.UndatedSignature);
    try testing.expect(!verdict.verified(.undefined));
}

test "a log's --show-signature lines are git log's, mergetags and all, for ssh signatures" {
    try logSignatures(.ssh);
}

test "a log's --show-signature lines are git log's, mergetags and all, for openpgp signatures" {
    try logSignatures(.openpgp);
}
