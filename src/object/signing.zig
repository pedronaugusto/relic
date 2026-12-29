//! Signing and verifying commits and tags the way git does: through the
//! program the configuration names, with git's arguments, and with the
//! signature where git puts it.
//!
//! A commit carries its signature as a `gpgsig` header — `gpgsig-sha256` in
//! a SHA-256 repository — after every other header, one line of the
//! signature per line of the header, each continuation line beginning with
//! a space. What is signed is the commit without that header, so taking the
//! header out again gives back the bytes the signature covers. A tag carries
//! its signature at the end of its message, and what is signed is
//! everything before it.
//!
//! `gpg.format` chooses the program: `openpgp` runs `gpg` as
//! `gpg --status-fd=2 -bsau <key>`, `x509` runs `gpgsm` the same way, and
//! `ssh` runs `ssh-keygen -Y sign -n git -f <key>`. `gpg.program`,
//! `gpg.<format>.program` and `user.signingKey` change the program and the
//! key, as they do in git; a program named there is run directly, as git
//! runs it, never through a shell. With no key configured, `gpg` and
//! `gpgsm` sign as the committer's `Name <email>` and `ssh-keygen` asks
//! `gpg.ssh.defaultKeyCommand`. Verifying runs the same programs the way git
//! does and reads their answer into a `Verdict`, whose letter is what git's
//! `%G?` prints.
//!
//! Running any of them needs the caller's `program.Programs`. With signing
//! configured — `commit.gpgSign`, `tag.gpgSign` — and no `Programs`, the
//! object is refused by name rather than written unsigned.
//!
//! A signature is handed to a verifier through a file, because both `gpg`
//! and `ssh-keygen` read the signature from a file and the signed bytes from
//! standard input. The file is made in the temporary directory the
//! caller's environment names, as git's is, and removed afterwards.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const message = @import("message.zig");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("object.zig");
const crud = @import("crud.zig");
const config_mod = @import("../config/config.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const date = @import("../text.zig").date;

/// Errors from signing and verifying.
pub const Error = error{
    /// A program or key path whose `~` names no home.
    UnexpandablePath,
    /// A program or file marked `:(optional)` whose stat failed other than
    /// by its not being there, which git dies on.
    UnstatablePath,
    /// Signing is asked for, by the caller or by `commit.gpgSign` or
    /// `tag.gpgSign`, and the caller gave no `program.Programs` to run the
    /// signer with. The object is not written unsigned in its place.
    SigningRequiresPrograms,
    /// `gpg.format` names a format git does not know.
    UnknownSignatureFormat,
    /// `user.signingKey`, `gpg.format`, `gpg.minTrustLevel`, a program or
    /// an SSH setting is a bare name with no value, which git dies on.
    MissingSigningValue,
    /// `gpg.minTrustLevel` names a level git does not know.
    UnknownTrustLevel,
    /// The signing program failed, or said nothing of a signature.
    /// `Signer.diagnostics` holds what it printed.
    SigningFailed,
    /// SSH signing needs `user.signingKey`, or a
    /// `gpg.ssh.defaultKeyCommand` that prints a key.
    NoSigningKey,
    /// SSH verification needs `gpg.ssh.allowedSignersFile`.
    AllowedSignersFileMissing,
    /// A signed commit with no committer that reads, or a tag with no such
    /// tagger, to say when it was signed: git checks no such signature.
    UndatedSignature,
    /// A signature in none of the formats git knows.
    UnknownSignature,
    /// `ssh-keygen -lf` named no fingerprint for the SSH signing key, which
    /// git dies on.
    KeyFingerprintFailed,
} || program.Error || fs.TempFile.Error || Allocator.Error || Io.File.OpenError || Io.Writer.Error ||
    Io.File.WritePositionalError || Io.Dir.DeleteFileError || Io.Dir.OpenError ||
    error{MalformedValue};

/// Where a tag message's signature starts — the last line that opens
/// one — or its length: git's `parse_signed_buffer`.
pub fn signedOffset(text: []const u8) usize {
    var match = text.len;
    var at: usize = 0;
    while (at < text.len) {
        if (Format.of(text[at..]) != null) match = at;
        const nl = std.mem.findScalarPos(u8, text, at, '\n');
        at = if (nl) |n| n + 1 else text.len;
    }
    return match;
}

/// The kinds of signature git makes.
pub const Format = enum {
    openpgp,
    x509,
    ssh,

    /// The program git runs for the format when none is configured.
    pub fn defaultProgram(f: Format) []const u8 {
        return switch (f) {
            .openpgp => "gpg",
            .x509 => "gpgsm",
            .ssh => "ssh-keygen",
        };
    }

    /// The format a signature is in, from its first line, or `null`.
    pub fn of(signature: []const u8) ?Format {
        const openings = [_]struct { text: []const u8, format: Format }{
            .{ .text = "-----BEGIN PGP SIGNATURE-----", .format = .openpgp },
            .{ .text = "-----BEGIN PGP MESSAGE-----", .format = .openpgp },
            .{ .text = "-----BEGIN SIGNED MESSAGE-----", .format = .x509 },
            .{ .text = "-----BEGIN SSH SIGNATURE-----", .format = .ssh },
        };
        for (openings) |o| {
            if (std.mem.startsWith(u8, signature, o.text)) return o.format;
        }
        return null;
    }
};

/// How far a key is trusted, as gpg reports it, lowest first.
pub const Trust = enum {
    undefined,
    never,
    marginal,
    fully,
    ultimate,

    fn parse(text: []const u8) ?Trust {
        inline for (@typeInfo(Trust).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(text, name)) return @field(Trust, name);
        }
        return null;
    }
};

/// What a signature check found: the letters git's `%G?` prints.
pub const Result = enum {
    /// `G`: good, from a key trusted at least marginally.
    good,
    /// `B`: bad.
    bad,
    /// `U`: good, from a key whose trust is unknown or none.
    good_untrusted,
    /// `X`: good, and the signature has expired.
    expired_signature,
    /// `Y`: good, by a key that has expired.
    expired_key,
    /// `R`: good, by a key that has been revoked.
    revoked_key,
    /// `E`: it could not be checked, which usually means the key is not
    /// there.
    cannot_check,
    /// `N`: there is no signature.
    none,

    /// The letter `%G?` prints.
    pub fn letter(r: Result) u8 {
        return switch (r) {
            .good => 'G',
            .bad => 'B',
            .good_untrusted => 'U',
            .expired_signature => 'X',
            .expired_key => 'Y',
            .revoked_key => 'R',
            .cannot_check => 'E',
            .none => 'N',
        };
    }

    /// The letter git's check itself records, which `%G?` then reads with
    /// the key's trust: a good signature is `G` however far its key is
    /// trusted. What a push certificate's `GIT_PUSH_CERT_STATUS` says.
    pub fn checkLetter(r: Result) u8 {
        return if (r == .good_untrusted) 'G' else r.letter();
    }
};

/// A signature check's answer.
pub const Verdict = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    result: Result = .none, // the verdict gpg's status lines give, as git's parse_gpg_output sets it
    trust: Trust = .undefined,
    /// The key that made the signature: a long key id, or an SSH key's
    /// fingerprint.
    key: ?[]const u8 = null,
    /// Who the key belongs to: the user id, or the SSH principal.
    signer: ?[]const u8 = null,
    fingerprint: ?[]const u8 = null,
    /// The primary key's fingerprint, when a subkey signed.
    primary_fingerprint: ?[]const u8 = null,
    /// What the program said for a person to read.
    output: []const u8 = "",
    /// gpg's machine-readable status lines, or the SSH output again.
    status: []const u8 = "",
    /// Whether the program itself accepted the signature: gpg exited well
    /// and reported a good signature, or `ssh-keygen` verified it for a
    /// principal the allowed signers name. A key the allowed signers do not
    /// name is `U` and not accepted, which is why git fails its check.
    accepted: bool = false,
    /// Why the signature could not be checked, or not to the end: a missing
    /// setting (`AllowedSignersFileMissing`), an object that does not say
    /// when it was signed, a program that did not start. `result` is then
    /// what git records for it, `N`, or `B` for an SSH signature once
    /// `ssh-keygen` was to be asked, and `verified` is false.
    unchecked: ?ErrorNamespace.Error = null,
    /// Whether the signature came as far as the program that checks it,
    /// started or not: a log's `--show-signature` says `No signature` of
    /// one that did not.
    reached_program: bool = false,

    /// Release the verdict.
    pub fn deinit(v: *Verdict) void {
        var arena = v.arena.promote(v.gpa);
        arena.deinit();
        v.* = undefined;
    }

    /// What `%G?` prints.
    pub fn letter(v: *const Verdict) u8 {
        return v.result.letter();
    }

    /// Whether `git verify-commit` or `git verify-tag` would succeed: a
    /// good signature, or one by a key since expired, from a key trusted at
    /// least as far as `minimum` — `gpg.minTrustLevel`, which is
    /// `undefined` unless set.
    pub fn verified(v: *const Verdict, minimum: Trust) bool {
        const good = switch (v.result) {
            .good, .good_untrusted, .expired_key => true,
            else => false,
        };
        return v.accepted and good and @backingInt(v.trust) >= @backingInt(minimum);
    }
};

/// Whether an object is signed: the configuration's word, or the caller's.
pub const Sign = enum {
    /// `commit.gpgSign` or `tag.gpgSign` decides.
    config,
    /// `-S`.
    always,
    /// `--no-gpg-sign`.
    never,
};

/// What a caller writing a commit or a tag says about signing it.
pub const Request = struct {
    sign: Sign = .config, // a caller's request, an option
    /// The key to sign with in place of `user.signingKey`: what `-S<key>`
    /// names.
    key: ?[]const u8 = null,
    /// Permission to run the signing program.
    programs: ?program.Programs,
};

/// The signing settings of a repository, and permission to run them.
pub const Signer = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    programs: program.Programs,
    format: Format,
    /// The program for `format`.
    program: []const u8,
    /// The program for each format, which a signature in another format
    /// than `format` is verified with: `gpg.<format>.program`, as git
    /// keeps one per format.
    format_programs: std.EnumArray(Format, []const u8),
    /// `user.signingKey`, as written.
    signing_key: ?[]const u8,
    /// The home a key file's `~` names.
    home: ?[]const u8,
    /// `gpg.ssh.defaultKeyCommand`.
    default_key_command: ?[]const u8,
    /// `gpg.ssh.allowedSignersFile`.
    allowed_signers: ?[]const u8,
    /// `gpg.ssh.revocationFile`.
    revocation_file: ?[]const u8,
    /// `gpg.minTrustLevel`.
    min_trust: Trust,
    /// Where the programs run, as git runs them, and so where a relative
    /// path in a setting is found from: `init`'s `base`.
    base: aegis.own.Unowned(Io.Dir),
    /// What the signing program printed when it failed.
    diagnostics: std.ArrayList(u8) = .empty,

    /// Read the settings from a repository's configuration. `base` is
    /// where git runs, the top of the working tree, else the git
    /// directory: the programs run there and a relative path setting is
    /// found from there. `config` is read here and not kept.
    pub fn init(gpa: Allocator, io: Io, config: *const config_mod.Config, base: Io.Dir, programs: program.Programs) Self.Error!Signer {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        // git's `git_gpg_config`, value by value: a bare name where a value
        // is wanted, a format or trust level it does not know, is refused
        // wherever it stands; the last good value decides. `gpg.program` and
        // `gpg.openpgp.program` are one setting.
        var format: Format = .openpgp;
        var chosen: std.EnumArray(Format, ?[]const u8) = .initFill(null);
        var min_trust: Trust = .undefined;
        var signing_key: ?[]const u8 = null;
        var default_key_command: ?[]const u8 = null;
        var allowed_signers: ?[]const u8 = null;
        var revocation_file: ?[]const u8 = null;
        var it = config.iterate(&.{
            "user.signingkey",           "gpg.format",                 "gpg.mintrustlevel",
            "gpg.ssh.defaultkeycommand", "gpg.ssh.allowedsignersfile", "gpg.ssh.revocationfile",
            "gpg.program",               "gpg.openpgp.program",        "gpg.x509.program",
            "gpg.ssh.program",
        });
        const home = config.sources.home;
        while (it.next()) |entry| {
            const value = entry.value orelse return error.MissingSigningValue;
            if (std.mem.eql(u8, entry.section, "user")) {
                // kept as written: an SSH key file's `~` is expanded where
                // it is signed with, as git expands it
                signing_key = value;
            } else if (entry.has_subsection and std.mem.eql(u8, entry.subsection, "ssh") and !std.mem.eql(u8, entry.name, "program")) {
                // Path settings: an `:(optional)` file that is not there
                // unsets the setting, as git's callback leaves it.
                if (std.mem.eql(u8, entry.name, "defaultkeycommand")) {
                    default_key_command = value;
                } else if (std.mem.eql(u8, entry.name, "allowedsignersfile")) {
                    allowed_signers = try pathSetting(arena, io, base, home, value);
                } else {
                    revocation_file = try pathSetting(arena, io, base, home, value);
                }
            } else if (std.mem.eql(u8, entry.name, "format")) {
                format = std.meta.stringToEnum(Format, value) orelse return error.UnknownSignatureFormat;
            } else if (std.mem.eql(u8, entry.name, "mintrustlevel")) {
                min_trust = Trust.parse(value) orelse return error.UnknownTrustLevel;
            } else {
                const this: Format = if (!entry.has_subsection) .openpgp else std.meta.stringToEnum(Format, entry.subsection).?;
                // An `:(optional)` program that is not there leaves the
                // one before it, as git's callback does.
                if (try pathSetting(arena, io, base, home, value)) |path| chosen.set(this, path);
            }
        }
        var format_programs: std.EnumArray(Format, []const u8) = undefined;
        for (std.enums.values(Format)) |each| format_programs.set(each, chosen.get(each) orelse each.defaultProgram());
        const program_name = format_programs.get(format);
        // The signer's own copies: the configuration may go before it.
        const kept_key: ?[]const u8 = if (signing_key) |value| try arena.dupe(u8, value) else null;
        const kept_command: ?[]const u8 = if (default_key_command) |value| try arena.dupe(u8, value) else null;
        const kept_home: ?[]const u8 = if (home) |value| try arena.dupe(u8, value) else null;

        // The arena's state is taken after its last allocation: a copy taken
        // earlier would not hold the blocks allocated after it, and they
        // would leak when the copy is freed.
        return .{
            .gpa = gpa,
            .arena = arena_instance.state,
            .programs = programs,
            .format = format,
            .program = program_name,
            .format_programs = format_programs,
            .signing_key = kept_key,
            .home = kept_home,
            .default_key_command = kept_command,
            .allowed_signers = allowed_signers,
            .revocation_file = revocation_file,
            .min_trust = min_trust,
            .base = .of(base),
        };
    }

    /// `config.pathSetting`, its failures in this namespace's words.
    fn pathSetting(arena: Allocator, io: Io, base: Io.Dir, home: ?[]const u8, value: []const u8) Self.Error!?[]u8 {
        return config_mod.pathSetting(arena, io, base, home, value) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnexpandablePath => error.UnexpandablePath,
            error.UnstatablePath => error.UnstatablePath,
            error.MissingPath => error.MissingSigningValue,
            error.Canceled => error.Canceled,
        };
    }

    /// Release the signer.
    pub fn deinit(signer: *Signer) void {
        signer.diagnostics.deinit(signer.gpa);
        var arena = signer.arena.promote(signer.gpa);
        arena.deinit();
        signer.* = undefined;
    }

    /// Sign `payload` and return the signature, which is the caller's.
    ///
    /// `key` beats `user.signingKey`; with neither, `gpg` and `gpgsm` sign
    /// as `identity`, the committer or the tagger, as git does.
    pub fn sign(signer: *Signer, io: Io, payload: []const u8, key: ?[]const u8, identity: ?object.Signature) Self.Error![]u8 {
        signer.diagnostics.clearRetainingCapacity();
        var arena_instance: std.heap.ArenaAllocator = .init(signer.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const chosen = key orelse signer.signing_key;
        return switch (signer.format) {
            .openpgp, .x509 => signer.signGpg(io, payload, chosen orelse blk: {
                const who = identity orelse return error.NoSigningKey;
                break :blk try crud.person(arena, who.name, who.email);
            }),
            .ssh => signer.signSsh(arena, io, payload, chosen orelse try signer.defaultSshKey(arena, io)),
        };
    }

    fn signGpg(signer: *Signer, io: Io, payload: []const u8, key: []const u8) ErrorNamespace.Error![]u8 {
        var outcome = try program.run(signer.gpa, io, signer.programs, .{
            .argv = &.{ signer.program, "--status-fd=2", "-bsau", key },
            .cwd = .{ .dir = signer.base },
        }, .{
            .input = payload,
        });
        defer outcome.deinit(signer.gpa);
        // A signature was made only if gpg says so on a line of its own.
        const created = std.mem.startsWith(u8, outcome.stderr, "[GNUPG:] SIG_CREATED ") or
            std.mem.find(u8, outcome.stderr, "\n[GNUPG:] SIG_CREATED ") != null;
        if (!outcome.succeeded() or !created) {
            try signer.diagnostics.appendSlice(signer.gpa, outcome.stderr);
            return error.SigningFailed;
        }
        return withoutCrBeforeLf(signer.gpa, outcome.stdout);
    }

    fn signSsh(signer: *Signer, arena: Allocator, io: Io, payload: []const u8, key: []const u8) ErrorNamespace.Error![]u8 {
        // A key given as text rather than as a file goes through a file, and
        // `-U` says its private half is in the agent.
        var key_file: ?TempFile = null;
        defer if (key_file) |*f| f.remove(io);
        var key_path: []const u8 = undefined;
        if (literalSshKey(key)) |text| {
            key_file = try TempFile.create(arena, io, signer.programs.environ, .{ .prefix = ".git_signing_key_tmp" }, text);
            key_path = key_file.?.path;
        } else key_path = try config_mod.interpolatePath(arena, key, signer.home);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ signer.program, "-Y", "sign", "-n", "git", "-f", key_path });
        if (key_file != null) try argv.append(arena, "-U");
        // With no file named, `ssh-keygen` signs its standard input and
        // writes the signature to its standard output.
        var outcome = try program.run(signer.gpa, io, signer.programs, .{ .argv = argv.items, .cwd = .{ .dir = signer.base } }, .{
            .input = payload,
        });
        defer outcome.deinit(signer.gpa);
        if (!outcome.succeeded() or Format.of(outcome.stdout) != .ssh) {
            try signer.diagnostics.appendSlice(signer.gpa, outcome.stderr);
            return error.SigningFailed;
        }
        return withoutCrBeforeLf(signer.gpa, outcome.stdout);
    }

    /// The first line `gpg.ssh.defaultKeyCommand` prints, when it is a key.
    fn defaultSshKey(signer: *Signer, arena: Allocator, io: Io) ErrorNamespace.Error![]const u8 {
        const command = signer.default_key_command orelse return error.NoSigningKey;
        const argv = try splitCommandLine(arena, command);
        if (argv.len == 0) return error.NoSigningKey;
        var outcome = try program.run(signer.gpa, io, signer.programs, .{ .argv = argv, .cwd = .{ .dir = signer.base } }, .{});
        defer outcome.deinit(signer.gpa);
        if (!outcome.succeeded()) return error.NoSigningKey;
        const end = std.mem.findScalar(u8, outcome.stdout, '\n') orelse outcome.stdout.len;
        const first = outcome.stdout[0..end];
        if (literalSshKey(first) == null) return error.NoSigningKey;
        return arena.dupe(u8, first);
    }

    /// A name for the key `sign` would use, as git's `get_signing_key_id`
    /// gives it for a push certificate's `pusher`: for `gpg` and `gpgsm`
    /// the key as configured or `identity`'s `Name <email>`, as they sign
    /// with it; for SSH the key's fingerprint, as `ssh-keygen -lf` prints
    /// it, the key read as git reads it there (a literal key on standard
    /// input, a file as written). The result is the caller's.
    pub fn keyId(signer: *Signer, io: Io, identity: ?object.Signature) Self.Error![]u8 {
        var arena_instance: std.heap.ArenaAllocator = .init(signer.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        switch (signer.format) {
            .openpgp, .x509 => {
                if (signer.signing_key) |key| return signer.gpa.dupe(u8, key);
                const who = identity orelse return error.NoSigningKey;
                return crud.person(signer.gpa, who.name, who.email);
            },
            .ssh => {
                const key = signer.signing_key orelse try signer.defaultSshKey(arena, io);
                const literal = literalSshKey(key);
                // git runs `ssh-keygen` itself here, not `gpg.ssh.program`.
                var outcome = try program.run(signer.gpa, io, signer.programs, .{
                    .argv = &.{ "ssh-keygen", "-lf", if (literal != null) "-" else key },
                    .cwd = .{ .dir = signer.base },
                }, .{ .input = literal orelse "" });
                defer outcome.deinit(signer.gpa);
                if (!outcome.succeeded()) return error.KeyFingerprintFailed;
                // `<bits> <fingerprint> <comment> (<type>)`
                var words = std.mem.splitScalar(u8, outcome.stdout, ' ');
                _ = words.next();
                const fingerprint = words.next() orelse return error.KeyFingerprintFailed;
                if (words.peek() == null) return error.KeyFingerprintFailed;
                return signer.gpa.dupe(u8, fingerprint);
            },
        }
    }

    /// Errors from `verify`: a signature in no format git knows, which git
    /// dies on. One that could not be checked is a verdict,
    /// `Verdict.unchecked`.
    pub const VerifyError = error{UnknownSignature} || Allocator.Error || Io.Cancelable;

    /// Check `signature` over `payload`. `signed_at` is the committer's or
    /// the tagger's time, which an SSH check holds the key's validity to.
    ///
    /// As in git, a check that cannot be made is an answer too, so one
    /// commit does not end the log it is in: `Verdict.unchecked` says why.
    pub fn verify(signer: *Signer, io: Io, payload: []const u8, signature: []const u8, signed_at: ?i64) VerifyError!Verdict {
        const format = Format.of(signature) orelse return error.UnknownSignature;
        var arena_instance: std.heap.ArenaAllocator = .init(signer.gpa);
        errdefer arena_instance.deinit();
        var verdict: Verdict = .{ .gpa = signer.gpa, .arena = undefined };
        const arena = arena_instance.allocator();
        // The program for the signature's own format, which need not be the
        // one this repository signs with.
        const program_name = signer.format_programs.get(format);
        const checked = switch (format) {
            .openpgp, .x509 => signer.verifyGpg(arena, io, program_name, format, payload, signature, &verdict),
            .ssh => signer.verifySsh(arena, io, program_name, payload, signature, signed_at, &verdict),
        };
        checked catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => |e| verdict.unchecked = e,
        };
        verdict.arena = arena_instance.state;
        return verdict;
    }

    fn verifyGpg(
        signer: *Signer,
        arena: Allocator,
        io: Io,
        program_name: []const u8,
        format: Format,
        payload: []const u8,
        signature: []const u8,
        verdict: *Verdict,
    ) ErrorNamespace.Error!void {
        var sig_file = try TempFile.create(arena, io, signer.programs.environ, .{ .prefix = ".git_vtag_tmp" }, signature);
        defer sig_file.remove(io);
        verdict.reached_program = true;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, program_name);
        if (format == .openpgp) try argv.append(arena, "--keyid-format=long");
        try argv.appendSlice(arena, &.{ "--status-fd=1", "--verify", sig_file.path, "-" });
        var outcome = try program.run(signer.gpa, io, signer.programs, .{ .argv = argv.items, .cwd = .{ .dir = signer.base } }, .{
            .input = payload,
        });
        defer outcome.deinit(signer.gpa);
        verdict.output = try arena.dupe(u8, outcome.stderr);
        verdict.status = try arena.dupe(u8, outcome.stdout);
        verdict.accepted = outcome.succeeded() and
            (std.mem.find(u8, outcome.stdout, "\n[GNUPG:] GOODSIG ") != null or
                std.mem.find(u8, outcome.stdout, "\n[GNUPG:] EXPKEYSIG ") != null);
        parseGpgStatus(verdict);
    }

    fn verifySsh(
        signer: *Signer,
        arena: Allocator,
        io: Io,
        program_name: []const u8,
        payload: []const u8,
        signature: []const u8,
        signed_at: ?i64,
        verdict: *Verdict,
    ) ErrorNamespace.Error!void {
        const allowed = signer.allowed_signers orelse return error.AllowedSignersFileMissing;
        var sig_file = try TempFile.create(arena, io, signer.programs.environ, .{ .prefix = ".git_vtag_tmp" }, signature);
        defer sig_file.remove(io);
        // From here on whatever is not `Good` is bad, as git has it, no
        // `ssh-keygen` to ask included.
        verdict.reached_program = true;
        verdict.result = .bad;
        verdict.trust = .never;

        // A key's validity window is compared with the time the object says
        // it was signed.
        var time: VerifyTime = try .init(arena, signed_at orelse 0);
        var principals = try signer.askSshKeygen(arena, io, &.{ program_name, "-Y", "find-principals", "-f", allowed, "-s", sig_file.path }, &time, "");
        defer principals.deinit(signer.gpa);

        var output: std.ArrayList(u8) = .empty;
        var err_output: std.ArrayList(u8) = .empty;
        if (!principals.succeeded() or principals.stdout.len == 0) {
            // No principal in the allowed signers: check the signature
            // alone, which shows whose key it is, and fail it.
            var checked = try signer.askSshKeygen(arena, io, &.{ program_name, "-Y", "check-novalidate", "-n", "git", "-s", sig_file.path }, &time, payload);
            defer checked.deinit(signer.gpa);
            try output.appendSlice(arena, checked.stdout);
            try err_output.appendSlice(arena, checked.stderr);
        } else {
            var lines = std.mem.splitScalar(u8, principals.stdout, '\n');
            while (lines.next()) |raw| {
                const principal = std.mem.trimEnd(u8, raw, "\r");
                if (principal.len == 0) continue;
                var check: std.ArrayList([]const u8) = .empty;
                try check.appendSlice(arena, &.{ program_name, "-Y", "verify", "-n", "git", "-f", allowed, "-I", principal, "-s", sig_file.path });
                if (signer.revocation_file) |revoked| {
                    // Refused, and not taken for one that is not there.
                    if (disk_names.tooLong(revoked)) return error.NameTooLong;
                    // Relative to where git runs, as git reads it.
                    if (disk_names.access(io, signer.base.get(), revoked)) |_| {
                        try check.appendSlice(arena, &.{ "-r", revoked });
                    } else |err| switch (err) {
                        error.FileNotFound => {},
                        else => |other| return other,
                    }
                }
                var checked = try signer.askSshKeygen(arena, io, check.items, &time, payload);
                defer checked.deinit(signer.gpa);
                output.clearRetainingCapacity();
                err_output.clearRetainingCapacity();
                try output.appendSlice(arena, checked.stdout);
                try err_output.appendSlice(arena, checked.stderr);
                if (checked.succeeded() and std.mem.startsWith(u8, checked.stdout, "Good")) {
                    verdict.accepted = true;
                    break;
                }
            }
        }

        const text = try message.stripSpace(arena, output.items, null);
        const errors = try message.stripSpace(arena, err_output.items, null);
        verdict.output = try std.mem.concat(arena, u8, &.{ text, principals.stderr, errors });
        verdict.status = verdict.output;
        parseSshOutput(verdict);
    }

    /// Run `ssh-keygen` with `argv` and the time it checks against. Where it
    /// does not take the time marked as UTC it is asked once more, and from
    /// then on, with the time bare.
    fn askSshKeygen(signer: *Signer, arena: Allocator, io: Io, argv: []const []const u8, time: *VerifyTime, input: []const u8) ErrorNamespace.Error!program.Outcome {
        while (true) {
            const timed: []const []const u8 = if (try time.option(arena)) |option| try std.mem.concat(arena, []const u8, &.{ argv, &.{option} }) else argv;
            var outcome = try program.run(signer.gpa, io, signer.programs, .{
                .argv = timed,
                .cwd = .{ .dir = signer.base },
                .set = time.environment(),
            }, .{ .input = input });
            if (time.digits == null or !time.marked or outcome.succeeded() or
                std.mem.find(u8, outcome.stderr, "Invalid \"verify-time\" option") == null) return outcome;
            outcome.deinit(signer.gpa);
            time.marked = false;
        }
    }
};

/// The moment a signature was made, as `ssh-keygen` is told it.
///
/// git writes it in the machine's zone, which relic is not told, so it is
/// written in UTC and marked so with a `Z`. OpenSSH takes that from 9.1 on;
/// an older `ssh-keygen` refuses the option, and is given the same digits
/// bare with UTC as its zone. It then reads a validity window in the
/// allowed signers in UTC too.
const VerifyTime = struct {
    /// `YYYYMMDDHHMMSS`, or null for the epoch and what is before it, which
    /// `ssh-keygen` takes for no time at all: git gives it none then.
    digits: ?[]const u8,
    marked: bool = true,

    /// `secs` since the epoch on the calendar relic shows every time on. One
    /// with no calendar date is the epoch, as git's `show_date` writes it.
    fn init(arena: Allocator, secs: i64) Allocator.Error!VerifyTime {
        if (secs <= 0) return .{ .digits = null };
        const cal = date.calendarUtc(secs);
        // From the epoch on, the year is never negative.
        const year = std.math.cast(u64, cal.year) orelse aegis.assert.never("a year from 1970 on is not negative");
        return .{ .digits = try arena.print("{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}", .{
            year,
            @as(u8, cal.month) + 1,
            cal.day,
            cal.hour,
            cal.minute,
            cal.second,
        }) };
    }

    fn option(time: VerifyTime, arena: Allocator) Allocator.Error!?[]const u8 {
        const digits = time.digits orelse return null;
        return try arena.print("-Overify-time={s}{s}", .{ digits, if (time.marked) "Z" else "" });
    }

    fn environment(time: VerifyTime) []const program.Var {
        return if (time.digits == null or time.marked) &.{} else &.{.{ .name = "TZ", .value = "UTC0" }};
    }
};

/// Read gpg's status lines as git reads them: the one result line, the key
/// and user id beside it, the fingerprints, and the trust. A second result
/// line means more than one signature, which git refuses to judge, and so
/// does this.
fn parseGpgStatus(v: *Verdict) void {
    const Line = struct { prefix: []const u8, result: ?Result, exclusive: bool, key: bool, uid: bool };
    const table = [_]Line{
        .{ .prefix = "GOODSIG ", .result = .good, .exclusive = true, .key = true, .uid = true },
        .{ .prefix = "BADSIG ", .result = .bad, .exclusive = true, .key = true, .uid = true },
        .{ .prefix = "ERRSIG ", .result = .cannot_check, .exclusive = true, .key = true, .uid = false },
        .{ .prefix = "EXPSIG ", .result = .expired_signature, .exclusive = true, .key = true, .uid = true },
        .{ .prefix = "EXPKEYSIG ", .result = .expired_key, .exclusive = true, .key = true, .uid = true },
        .{ .prefix = "REVKEYSIG ", .result = .revoked_key, .exclusive = true, .key = true, .uid = true },
    };
    var seen_exclusive = false;
    var lines = std.mem.splitScalar(u8, v.status, '\n');
    while (lines.next()) |raw| {
        const line = if (std.mem.startsWith(u8, raw, "[GNUPG:] ")) raw["[GNUPG:] ".len..] else continue;
        for (table) |entry| {
            if (!std.mem.startsWith(u8, line, entry.prefix)) continue;
            if (entry.exclusive) {
                if (seen_exclusive) return fail(v);
                seen_exclusive = true;
            }
            v.result = entry.result.?;
            const rest = line[entry.prefix.len..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
            v.key = rest[0..space];
            if (entry.uid and space < rest.len) v.signer = rest[space + 1 ..];
            break;
        } else if (std.mem.startsWith(u8, line, "VALIDSIG ")) {
            var fields = std.mem.splitScalar(u8, line["VALIDSIG ".len..], ' ');
            v.fingerprint = fields.next();
            // The primary key's fingerprint is the tenth field, and only an
            // OpenPGP signature has one.
            var i: usize = 0;
            while (fields.next()) |field| {
                i += 1;
                if (i == 9) v.primary_fingerprint = field;
            }
        } else if (std.mem.startsWith(u8, line, "TRUST_")) {
            const rest = line["TRUST_".len..];
            const end = std.mem.findAny(u8, rest, " \n") orelse rest.len;
            v.trust = Trust.parse(rest[0..end]) orelse return fail(v);
        }
    }
    if (v.result == .good and (v.trust == .undefined or v.trust == .never)) v.result = .good_untrusted;
}

fn fail(v: *Verdict) void {
    v.result = .cannot_check;
    v.key = null;
    v.signer = null;
    v.fingerprint = null;
    v.primary_fingerprint = null;
}

/// Read `ssh-keygen`'s answer as git reads it. `Good "git" signature for
/// <principal> with <type> key <fingerprint>` is good and trusted;
/// `Good "git" signature with …`, from a key no allowed signer names, is good
/// and untrusted; anything else is bad.
fn parseSshOutput(v: *Verdict) void {
    v.result = .bad;
    v.trust = .never;
    const end = std.mem.findScalar(u8, v.output, '\n') orelse v.output.len;
    var line = v.output[0..end];
    const for_prefix = "Good \"git\" signature for ";
    const with_prefix = "Good \"git\" signature with ";
    if (std.mem.startsWith(u8, line, for_prefix)) {
        const principal_start = line[for_prefix.len..];
        // The principal may itself hold " with ", so the last one ends it.
        const last = std.mem.findLast(u8, principal_start, " with ") orelse return;
        v.result = .good;
        v.trust = .fully;
        v.signer = principal_start[0..last];
        line = principal_start[last + 1 ..];
    } else if (std.mem.startsWith(u8, line, with_prefix)) {
        v.result = .good_untrusted;
        v.trust = .undefined;
        line = line[with_prefix.len..];
    } else return;
    const key_at = std.mem.find(u8, line, "key ") orelse {
        v.result = .bad;
        return;
    };
    v.fingerprint = line[key_at + 4 ..];
    v.key = v.fingerprint;
}

/// A signed object taken apart: what the signature covers, and the
/// signature. Both are the caller's.
pub const Signed = struct {
    pub const Error = ErrorNamespace.Error;

    payload: []u8,
    signature: []u8,

    /// Release both.
    pub fn deinit(s: *Signed, gpa: Allocator) void {
        gpa.free(s.payload);
        gpa.free(s.signature);
        s.* = undefined;
    }
};

/// The header a commit's signature goes in for this hash.
pub fn commitHeader(kind: hash.Kind) []const u8 {
    return switch (kind) {
        .sha1 => "gpgsig",
        .sha256 => "gpgsig-sha256",
    };
}

/// Take a commit's signature out of it, as git does: the header for this
/// hash is the signature, unfolded, and every `gpgsig` header — this hash's
/// or another's — comes out of the payload. `null` when it is not signed.
pub fn splitCommit(gpa: Allocator, kind: hash.Kind, bytes: []const u8) Allocator.Error!?Signed {
    const header = commitHeader(kind);
    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(gpa);
    var signature: std.ArrayList(u8) = .empty;
    errdefer signature.deinit(gpa);
    var in_signature = false;
    var other_signature = false;
    var saw = false;
    var at: usize = 0;
    while (at < bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, at, '\n');
        var next = if (nl) |n| n + 1 else bytes.len;
        const line = bytes[at..next];
        var sig: ?[]const u8 = null;
        if (in_signature and line[0] == ' ') {
            sig = line[1..];
        } else if (std.mem.startsWith(u8, line, header) and line.len > header.len and line[header.len] == ' ') {
            sig = line[header.len + 1 ..];
            other_signature = false;
        } else if (std.mem.startsWith(u8, line, "gpgsig")) {
            other_signature = true;
        } else if (other_signature and line[0] != ' ') {
            other_signature = false;
        }
        if (sig) |s| {
            try signature.appendSlice(gpa, s);
            saw = true;
            in_signature = true;
        } else {
            // The message is past the headers, and all of it is payload.
            if (line[0] == '\n') next = bytes.len;
            if (!other_signature) try payload.appendSlice(gpa, bytes[at..next]);
            in_signature = false;
        }
        at = next;
    }
    if (!saw) {
        payload.deinit(gpa);
        signature.deinit(gpa);
        return null;
    }
    return .{ .payload = try payload.toOwnedSlice(gpa), .signature = try signature.toOwnedSlice(gpa) };
}

/// Take a tag's signature out of it, as git does: the signature starts at
/// the last line that opens one, and a `gpgsig` header in the tag's own
/// headers comes out of the payload. `null` when it is not signed.
pub fn splitTag(gpa: Allocator, bytes: []const u8) Allocator.Error!?Signed {
    var match: usize = bytes.len;
    var at: usize = 0;
    while (at < bytes.len) {
        if (Format.of(bytes[at..]) != null) match = at;
        const nl = std.mem.findScalarPos(u8, bytes, at, '\n');
        at = if (nl) |n| n + 1 else bytes.len;
    }
    if (match == bytes.len) return null;
    const payload = try removeHeaderSignatures(gpa, bytes[0..match]);
    errdefer gpa.free(payload);
    return .{ .payload = payload, .signature = try gpa.dupe(u8, bytes[match..]) };
}

fn removeHeaderSignatures(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_signature = false;
    var at: usize = 0;
    while (at < bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, at, '\n');
        var next = if (nl) |n| n + 1 else bytes.len;
        const line = bytes[at..next];
        if (in_signature and line[0] == ' ') {
            // Still inside the signature header.
        } else if ((std.mem.startsWith(u8, line, "gpgsig ") or std.mem.startsWith(u8, line, "gpgsig-sha256 "))) {
            in_signature = true;
        } else {
            if (line[0] == '\n') next = bytes.len;
            try out.appendSlice(gpa, bytes[at..next]);
            in_signature = false;
        }
        at = next;
    }
    return out.toOwnedSlice(gpa);
}

/// Errors from `signCommit`.
pub const SignCommitError = Error || object.Commit.WriteError;

/// A commit's bytes, signed: the fields written once to be signed, then
/// again with the signature as the last header.
pub fn signCommit(io: Io, signer: *Signer, kind: hash.Kind, fields: object.Commit.Fields, key: ?[]const u8) SignCommitError![]u8 {
    const gpa = signer.gpa;
    const payload = try object.Commit.build(gpa, kind, fields);
    defer gpa.free(payload);
    const signature = try signer.sign(io, payload, key, fields.committer);
    defer gpa.free(signature);
    const value = if (std.mem.endsWith(u8, signature, "\n")) signature[0 .. signature.len - 1] else signature;

    const extra = try gpa.alloc(object.ExtraHeader, fields.extra.len + 1);
    defer gpa.free(extra);
    @memcpy(extra[0..fields.extra.len], fields.extra);
    extra[fields.extra.len] = .{ .name = commitHeader(kind), .value = value };
    var signed = fields;
    signed.extra = extra;
    return object.Commit.build(gpa, kind, signed);
}

/// Errors from `signTag`.
pub const SignTagError = Error || object.Tag.WriteError;

/// A tag's bytes, signed: the tag with the signature after its message.
pub fn signTag(io: Io, signer: *Signer, kind: hash.Kind, fields: object.Tag.Fields, key: ?[]const u8) SignTagError![]u8 {
    const gpa = signer.gpa;
    const payload = try object.Tag.build(gpa, kind, fields);
    defer gpa.free(payload);
    const signature = try signer.sign(io, payload, key, fields.tagger);
    defer gpa.free(signature);
    return std.mem.concat(gpa, u8, &.{ payload, signature });
}

/// Errors from `verifyCommit`.
pub const VerifyCommitError = Signer.VerifyError;

/// Check a commit's signature: `git verify-commit`, or `%G?` in a log.
pub fn verifyCommit(io: Io, signer: *Signer, kind: hash.Kind, bytes: []const u8) VerifyCommitError!Verdict {
    var split = (try splitCommit(signer.gpa, kind, bytes)) orelse return .{ .gpa = signer.gpa, .arena = .{} };
    defer split.deinit(signer.gpa);
    return verifySigned(io, signer, split, "committer");
}

/// Errors from `verifyTag`.
pub const VerifyTagError = Signer.VerifyError;

/// Check a tag's signature: `git verify-tag`.
pub fn verifyTag(io: Io, signer: *Signer, bytes: []const u8) VerifyTagError!Verdict {
    var split = (try splitTag(signer.gpa, bytes)) orelse return .{ .gpa = signer.gpa, .arena = .{} };
    defer split.deinit(signer.gpa);
    return verifySigned(io, signer, split, "tagger");
}

/// Check a commit's or a tag's signature, made when the ident of `header`
/// says. As git's `parse_payload_metadata` has it, an object where that
/// line is missing or no ident is not checked at all.
fn verifySigned(io: Io, signer: *Signer, split: Signed, header: []const u8) Signer.VerifyError!Verdict {
    const undated: Verdict = .{ .gpa = signer.gpa, .arena = .{}, .unchecked = error.UndatedSignature };
    const line = object.findHeader(split.payload, 0, header) orelse return undated;
    const ident = object.Signature.parse(split.payload[line.start..line.end]) catch return undated;
    return signer.verify(io, split.payload, split.signature, ident.when_secs);
}

/// A literal SSH key in place of a file: `key::<key>`, or a line that
/// begins `ssh-`. The key text, or `null` for a path.
fn literalSshKey(text: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, "key::")) return text["key::".len..];
    if (std.mem.startsWith(u8, text, "ssh-")) return text;
    return null;
}

/// A signature with every CR that ends a line taken out, as git 2.56's
/// `strip_cr_before_lf` takes them out for a signer run on Windows: a CR
/// anywhere else is the signature's own.
fn withoutCrBeforeLf(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, bytes.len);
    var n: usize = 0;
    for (bytes, 0..) |c, i| {
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out[n] = c;
        n += 1;
    }
    return gpa.realloc(out, n);
}

/// A command line split into words the way git splits
/// `gpg.ssh.defaultKeyCommand`: at whitespace, with single and double quotes
/// and backslashes keeping a word together, and no shell.
fn splitCommandLine(arena: Allocator, line: []const u8) Allocator.Error![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote != 0) {
            if (c == quote) {
                quote = 0;
            } else if (c == '\\' and quote == '"' and i + 1 < line.len) {
                i += 1;
                try word.append(arena, line[i]);
            } else try word.append(arena, c);
            continue;
        }
        switch (c) {
            ' ', '\t', '\n' => if (in_word) {
                try words.append(arena, try word.toOwnedSlice(arena));
                in_word = false;
            },
            '\'', '"' => {
                quote = c;
                in_word = true;
            },
            '\\' => {
                in_word = true;
                if (i + 1 < line.len) {
                    i += 1;
                    try word.append(arena, line[i]);
                }
            },
            else => {
                in_word = true;
                try word.append(arena, c);
            },
        }
    }
    if (in_word) try words.append(arena, try word.toOwnedSlice(arena));
    return words.items;
}

const TempFile = fs.TempFile;

//=========================================================================
// Tests
//=========================================================================

const testing = std.testing;

test "a signer whose settings outgrow the arena's first block frees every one of them" {
    // Values long enough that each takes a block of its own. The arena's
    // state was taken before the last four were allocated, so those blocks
    // were not in it and leaked; a long path in a test's home was enough.
    const gpa = std.testing.allocator;
    const long = "/" ++ @as([5000]u8, @splat('k'));
    var config = try config_mod.Config.parseText(gpa, "[gpg]\n\tformat = ssh\n" ++
        "[user]\n\tsigningKey = " ++ long ++ "/id\n" ++
        "[gpg \"ssh\"]\n" ++
        "\tdefaultKeyCommand = " ++ long ++ "/cmd\n" ++
        "\tallowedSignersFile = " ++ long ++ "/allowed\n" ++
        "\trevocationFile = " ++ long ++ "/revoked\n", .local);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var signer = try Signer.init(gpa, std.testing.io, &config, Io.Dir.cwd(), .{ .environ = &environ });
    defer signer.deinit();
    try std.testing.expectEqualStrings(long ++ "/id", signer.signing_key.?);
    try std.testing.expectEqualStrings(long ++ "/revoked", signer.revocation_file.?);
}

test "a signer outlives the configuration it was made from" {
    const gpa = std.testing.allocator;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var signer = made: {
        const home = try gpa.dupe(u8, "/home/ada");
        defer gpa.free(home);
        var config = try config_mod.Config.parseText(gpa, "[gpg]\n\tformat = ssh\n" ++
            "[user]\n\tsigningKey = ~/.ssh/id\n" ++
            "[gpg \"ssh\"]\n\tdefaultKeyCommand = ssh-add -L\n", .local);
        defer config.deinit();
        config.sources.home = home;
        break :made try Signer.init(gpa, std.testing.io, &config, Io.Dir.cwd(), .{ .environ = &environ });
    };
    defer signer.deinit();
    try std.testing.expectEqualStrings("~/.ssh/id", signer.signing_key.?);
    try std.testing.expectEqualStrings("ssh-add -L", signer.default_key_command.?);
    try std.testing.expectEqualStrings("/home/ada", signer.home.?);
}

test "with no key named, the key is the person a commit's ident names" {
    const gpa = std.testing.allocator;
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var signer = try Signer.init(gpa, std.testing.io, &config, Io.Dir.cwd(), .{ .environ = &environ });
    defer signer.deinit();
    const id = try signer.keyId(std.testing.io, .{ .name = "Ada,", .email = " a@b ", .when_secs = 0, .offset_minutes = 0 });
    defer gpa.free(id);
    try std.testing.expectEqualStrings("Ada <a@b>", id);
}

test "a commit's signature comes out as git takes it out, other hashes' too" {
    const gpa = testing.allocator;
    const bytes =
        "tree 1111111111111111111111111111111111111111\n" ++
        "author A <a@b> 1 +0000\n" ++
        "committer A <a@b> 1 +0000\n" ++
        "gpgsig-sha256 -----BEGIN PGP SIGNATURE-----\n" ++
        " other\n" ++
        "gpgsig -----BEGIN PGP SIGNATURE-----\n" ++
        " \n" ++
        " body\n" ++
        " -----END PGP SIGNATURE-----\n" ++
        "\n" ++
        "message\n gpgsig not a header\n";
    var split = (try splitCommit(gpa, .sha1, bytes)).?;
    defer split.deinit(gpa);
    try testing.expectEqualStrings(
        "tree 1111111111111111111111111111111111111111\n" ++
            "author A <a@b> 1 +0000\n" ++
            "committer A <a@b> 1 +0000\n" ++
            "\n" ++
            "message\n gpgsig not a header\n",
        split.payload,
    );
    try testing.expectEqualStrings("-----BEGIN PGP SIGNATURE-----\n\nbody\n-----END PGP SIGNATURE-----\n", split.signature);
    try testing.expect((try splitCommit(gpa, .sha1, "tree 1\n\nno signature\n")) == null);
}

test "a tag's signature is the last block that opens one" {
    const gpa = testing.allocator;
    const bytes = "object 1\ntype commit\ntag v1\n\nmessage\n-----BEGIN SSH SIGNATURE-----\nnot this\n-----BEGIN PGP SIGNATURE-----\nthis\n";
    var split = (try splitTag(gpa, bytes)).?;
    defer split.deinit(gpa);
    try testing.expectEqualStrings("object 1\ntype commit\ntag v1\n\nmessage\n-----BEGIN SSH SIGNATURE-----\nnot this\n", split.payload);
    try testing.expectEqualStrings("-----BEGIN PGP SIGNATURE-----\nthis\n", split.signature);
}

test "gpg's status lines read as git reads them" {
    var v: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    v.status =
        \\[GNUPG:] NEWSIG relic@example.com
        \\[GNUPG:] GOODSIG B945CF259336F221 Relic Test <relic@example.com>
        \\[GNUPG:] VALIDSIG F5E3 2026-09-23 1790200136 0 4 0 22 10 00 A1B2
        \\[GNUPG:] TRUST_ULTIMATE 0 pgp relic@example.com
        \\
    ;
    parseGpgStatus(&v);
    try expect.equal(@as(u8, 'G'), v.letter());
    try testing.expectEqualStrings("B945CF259336F221", v.key.?);
    try testing.expectEqualStrings("Relic Test <relic@example.com>", v.signer.?);
    try testing.expectEqualStrings("F5E3", v.fingerprint.?);
    try testing.expectEqualStrings("A1B2", v.primary_fingerprint.?);
    try expect.equal(Trust.ultimate, v.trust);

    var untrusted: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    untrusted.status = "[GNUPG:] GOODSIG AB Someone\n[GNUPG:] TRUST_UNDEFINED 0 pgp\n";
    untrusted.accepted = true;
    parseGpgStatus(&untrusted);
    try expect.equal(@as(u8, 'U'), untrusted.letter());
    try testing.expect(untrusted.verified(.undefined));
    try testing.expect(!untrusted.verified(.marginal));

    var twice: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    twice.status = "[GNUPG:] GOODSIG AB One\n[GNUPG:] BADSIG CD Two\n";
    parseGpgStatus(&twice);
    try expect.equal(@as(u8, 'E'), twice.letter());
    try testing.expect(twice.key == null);

    var missing: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    missing.status = "[GNUPG:] ERRSIG B945CF259336F221 22 10 00 1790200136 9 F5E3\n[GNUPG:] NO_PUBKEY B945CF259336F221\n";
    parseGpgStatus(&missing);
    try expect.equal(@as(u8, 'E'), missing.letter());
}

test "ssh-keygen's answer reads as git reads it" {
    var good: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    good.output = "Good \"git\" signature for a with b with ED25519 key SHA256:abc\n";
    parseSshOutput(&good);
    try expect.equal(@as(u8, 'G'), good.letter());
    try testing.expectEqualStrings("a with b", good.signer.?);
    try testing.expectEqualStrings("SHA256:abc", good.key.?);

    var unknown: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    unknown.output = "Good \"git\" signature with ED25519 key SHA256:abc\n";
    parseSshOutput(&unknown);
    try expect.equal(@as(u8, 'U'), unknown.letter());

    var bad: Verdict = .{ .gpa = testing.allocator, .arena = .{} };
    bad.output = "Signature verification failed\n";
    parseSshOutput(&bad);
    try expect.equal(@as(u8, 'B'), bad.letter());
}

test "the verify time is the moment in UTC, marked so, or bare with UTC as the program's zone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var time: VerifyTime = try .init(arena, 1_700_000_000);
    try testing.expectEqualStrings("-Overify-time=20231114221320Z", (try time.option(arena)).?);
    try expect.equal(@as(usize, 0), time.environment().len);
    time.marked = false;
    try testing.expectEqualStrings("-Overify-time=20231114221320", (try time.option(arena)).?);
    try testing.expectEqualStrings("TZ", time.environment()[0].name);
}

test "no verify time is given for the epoch or before it, one with no calendar date is the epoch, and the last of year 9999 is itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { i64, ?[]const u8 }{
        .{ -1, null },
        .{ 0, null },
        .{ 1, "19700101000001" },
        .{ std.math.maxInt(i64), "19700101000000" },
        .{ 253_402_300_799, "99991231235959" },
        .{ 253_402_300_800, "100000101000000" },
    }) |case| {
        const time: VerifyTime = try .init(arena, case[0]);
        if (case[1]) |digits| try testing.expectEqualStrings(digits, time.digits.?) else try testing.expect(time.digits == null);
    }
}

test "a key command splits into words without a shell" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const words = try splitCommandLine(arena.allocator(), "ssh-add -L 'a b' \"c\\\"d\" e\\ f");
    try expect.equal(@as(usize, 5), words.len);
    try testing.expectEqualStrings("ssh-add", words[0]);
    try testing.expectEqualStrings("a b", words[2]);
    try testing.expectEqualStrings("c\"d", words[3]);
    try testing.expectEqualStrings("e f", words[4]);
}

test "fuzz: any commit bytes split into a payload and a signature or into nothing" {
    try shakedown.check(testing.allocator, {}, fuzzSplit, .{});
}

fn fuzzSplit(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = testing.allocator;
    var scratch: [1024]u8 = undefined;
    const bytes = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(bytes);
    if (try splitCommit(gpa, .sha1, bytes)) |value| {
        var split = value;
        defer split.deinit(gpa);
        try testing.expect(split.payload.len + split.signature.len <= bytes.len);
    }
    if (try splitTag(gpa, bytes)) |value| {
        var split = value;
        defer split.deinit(gpa);
        try testing.expect(Format.of(split.signature) != null);
    }
    var v: Verdict = .{ .gpa = gpa, .arena = .{} };
    v.status = bytes;
    parseGpgStatus(&v);
    v.output = bytes;
    parseSshOutput(&v);
}

test "a CR is taken out of a signature only where it ends a line" {
    const gpa = std.testing.allocator;
    const got = try withoutCrBeforeLf(gpa, "-----BEGIN\r\nbody\rmore\r\n\r\r\nend\r");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("-----BEGIN\nbody\rmore\n\r\nend\r", got);
}
