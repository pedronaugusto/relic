const std = @import("std");
const expect = @import("shakedown").expect;
const relic = @import("../relic.zig");
/// relic_lfs's root.
const relic_lfs = @import("../lfs.zig");
test "pattern constructors take defaulted policy options" {
    inline for (.{ relic.worktree.ignore, relic.worktree.attributes.Attrs, relic.worktree.sparse.Patterns }) |T| {
        const options = @typeInfo(@TypeOf(T.init)).@"fn".param_types[1].?;
        try std.testing.expect(@typeInfo(options) == .@"struct");
    }
    try std.testing.expect(!@hasDecl(relic.worktree.sparse.Patterns, "loadMode"));
    const options = @typeInfo(@TypeOf(relic.worktree.sparse.Patterns.load)).@"fn".param_types[3].?;
    try std.testing.expect(@typeInfo(options) == .@"struct");
}

test "public operations keep policy in option fields" {
    const operations = .{ relic.repo.hooks.Runner.postMerge, relic.commit.hooks.Hooks.init, relic.commit.trailer.block, relic.rev_walk.mailmap.Mailmap.addFileAt, relic.transport.remote_helper.Helper.list, relic.pretty.refs.Listing.write, relic.transport.policy.allowed, relic_lfs.api.gitRemoteUrl, relic_lfs.FetchPattern.compile };
    inline for (operations) |operation| {
        inline for (@typeInfo(@TypeOf(operation)).@"fn".param_types) |parameter| {
            if (parameter) |T| try std.testing.expect(T != bool and T != ?bool);
        }
    }
}

test "conversion handles use open and explicit cleanup Io" {
    const Session = relic.worktree.convert.Session;
    try std.testing.expect(@hasDecl(Session, "open"));
    try std.testing.expect(!@hasDecl(Session, "init"));
    try expect.equal(@as(usize, 2), @typeInfo(@TypeOf(Session.deinit)).@"fn".param_types.len);
}

test "the permission to run programs has no default" {
    @setEvalBranchQuota(10_000);
    const structs = .{
        relic.archive.remote.ServeOptions,
        relic.commit.signing.Request,
        relic.maintenance.GcOptions,
        relic.maintenance.PruneOptions,
        relic.maintenance.ReachOptions,
        relic.maintenance.RepackOptions,
        relic.maintenance.RunOptions,
        relic.submodule.DiffWriter,
        relic.transport.credential.Options,
        relic.transport.smart_http.Options,
        relic.transport.upload_pack.Options,
        relic.worktree.convert.Session.Options,
        relic.transport.ssh.Options,
    };
    inline for (structs) |Options| {
        const info = @typeInfo(Options).@"struct";
        comptime var required = false;
        inline for (info.field_names, info.field_attrs) |name, attributes| {
            if (comptime std.mem.eql(u8, name, "programs")) required = attributes.default_value_ptr == null;
        }
        try std.testing.expect(required);
    }
}

/// Whether `Options` has the field `name`, without a default.
fn isRequired(comptime Options: type, comptime name: []const u8) bool {
    const info = @typeInfo(Options).@"struct";
    for (info.field_names, info.field_attrs) |field, attributes| {
        if (std.mem.eql(u8, field, name)) return attributes.default_value_ptr == null;
    }
    return false;
}

test "what an operation on a repository may run is one field, said and never left out" {
    @setEvalBranchQuota(20_000);
    const structs = .{
        relic.archive.Options,
        relic.commit.Options,
        relic.commit.history.Options,
        relic.commit.merging.Options,
        relic.commit.merging.ConcludeOptions,
        relic.commit.merging.AbortOptions,
        relic.commit.replay.Options,
        relic.commit.sequencer.Options,
        relic.commit.sequencer.ResetOptions,
        relic.commit.stash.PushOptions,
        relic.commit.stash.ApplyOptions,
        relic.commit.stash.CreateOptions,
        relic.commit.stash.AutostashOptions,
        relic.commit.stash.RestoreOptions,
        relic.commit.rebase.Options,
        relic.commit.rebase.CleanOptions,
        relic.commit.reset.Options,
        relic.merge.three_way.Options,
        relic.merge.rerere.Options,
        relic.merge.rerere.AfterStopOptions,
        relic.worktree.sparse_checkout.Options,
        relic.worktree.sparse_checkout.DisableOptions,
        relic.worktree.move.Options,
        relic.worktree.partial.Options,
        relic.worktree.partial.WriteOptions,
        relic.worktree.remove.Options,
        relic.patch.am.Options,
        relic.patch.apply.Options,
        relic.patch.commit_diff.Options,
        relic.rev_walk.bisect.Options,
        relic.rev_walk.bisect.RunOptions,
        relic.rev_walk.describe.Options,
        relic.submodule.AddOptions,
        relic.submodule.GitmodulesStagedOptions,
    };
    inline for (structs) |Options| {
        try std.testing.expect(comptime isRequired(Options, "grants"));
        inline for (.{ "filters", "programs", "hooks" }) |name| try std.testing.expect(!@hasField(Options, name));
    }
    inline for (.{ "programs", "hooks", "filters" }) |name| try std.testing.expect(comptime isRequired(relic.repo.Grants, name));
}

test "the hooks a ref move runs have no default" {
    @setEvalBranchQuota(10_000);
    const structs = .{
        relic.commit.branch.DeleteOptions,
        relic.commit.branch.MergedOptions,
        relic.commit.branch.Options,
        relic.commit.branch.RenameOptions,
        relic.commit.head.Log,
        relic.commit.notes.MergeOptions,
        relic.commit.notes.RefOptions,
        relic.commit.notes.RewriteOptions,
        relic.commit.notes.WriteOptions,
        relic.commit.replay.UpdateOptions,
        relic.commit.stash.DropOptions,
        relic.commit.stash.StoreOptions,
        relic.fast.importer.Options,
        relic.maintenance.GcOptions,
        relic.maintenance.PackRefsOptions,
        relic.maintenance.RunOptions,
        relic.submodule.BranchOptions,
        relic.submodule.CloneRequest,
        relic.submodule.FetchRequest,
        relic.submodule.MoverOptions,
        relic.submodule.UpdateOptions,
        relic.transport.bundle_uri.Options,
        relic.transport.clone.Options,
        relic.transport.fetch.Options,
        relic.transport.push.Options,
        relic.transport.remote_helper.FetchOptions,
        relic.transport.remote_helper.PushOptions,
    };
    inline for (structs) |Options| try std.testing.expect(comptime isRequired(Options, "hooks"));
}

test "an index file is written with the lock its caller says" {
    const info = @typeInfo(relic.index.FileOptions).@"struct";
    inline for (info.field_names, info.field_attrs) |name, attributes| {
        try expect.equal(comptime std.mem.eql(u8, name, "lock"), attributes.default_value_ptr == null);
    }
    try std.testing.expect(!@hasField(relic.index.WriteOptions, "lock"));
}

test "the rules a working tree is read by, and the tree its status is against, are said and never left out" {
    @setEvalBranchQuota(10_000);
    const Rules = relic.worktree.engine.Rules;
    const info = @typeInfo(Rules).@"struct";
    inline for (info.field_names, info.field_attrs) |name, attributes| {
        try expect.equal(comptime !std.mem.eql(u8, name, "submodules"), attributes.default_value_ptr == null);
    }
    const said = .{
        .{ relic.worktree.engine.StatusOptions, "rules" },
        .{ relic.worktree.engine.StatusOptions, "head_tree" },
        .{ relic.worktree.engine.CheckoutOptions, "rules" },
        .{ relic.worktree.engine.VerifyOptions, "rules" },
        .{ relic.worktree.engine.AddOptions, "rules" },
        .{ relic.worktree.convert.Session.Options, "filters" },
        .{ relic.repo.Repository.LoadWorktreeOptions, "filters" },
    };
    inline for (said) |each| {
        const options = @typeInfo(each[0]).@"struct";
        comptime var required = false;
        inline for (options.field_names, options.field_attrs) |name, attributes| {
            if (comptime std.mem.eql(u8, name, each[1])) required = attributes.default_value_ptr == null;
        }
        try std.testing.expect(required);
    }
    // The ignore rules have one place.
    try std.testing.expect(!@hasField(relic.worktree.engine.CheckoutOptions, "ignore"));
    try std.testing.expect(!@hasField(relic.worktree.engine.VerifyOptions, "ignore"));
}
