//! The git the comparisons run against is git's latest release or newer,
//! asked once before the tests run: the build runs this where they run (on
//! the riscv64 machine under `-Dci-vm`), and it fails, naming both releases,
//! when the git the tests would find is older. Asked in the tests, each test
//! process would end at its first git and Zig would start another for the
//! next test, so a run against an older git failed every comparison one
//! process at a time. A newer git, git's development branch among them, runs.
//! A machine with no git skips the comparisons, but a hosted job with none
//! fails here, by name: there the job's git is the runner's or preflight's,
//! and a comparison must not pass by never running.
const std = @import("std");
const conduit = @import("conduit");
const git_release = @import("git_release.zig");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const environ = init.minimal.environ;
    const program = git_release.program(a, environ);
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    const missing = "relic compares against git {f} or newer (src/testing/git_release.zig `latest`), and this hosted job has no git that runs ({s}: {s}): preflight's held git (ci/workflow.json `git`) names the job's in PREFLIGHT_GIT\n";
    const hosted = git_release.hostedJob(a, environ);
    var result = conduit.run(a, init.io, .{ .argv = &.{ program, "--version" } }) catch |err| {
        if (!hosted) return 0;
        try stderr.interface.print(missing, .{ git_release.latest, program, @errorName(err) });
        try stderr.interface.flush();
        return 1;
    };
    defer result.deinit();
    switch (result.term()) {
        .exited => |code| if (code != 0) {
            if (!hosted) return 0;
            try stderr.interface.print(missing, .{ git_release.latest, program, "it exited non-zero" });
            try stderr.interface.flush();
            return 1;
        },
        else => {
            if (!hosted) return 0;
            try stderr.interface.print(missing, .{ git_release.latest, program, "it did not exit" });
            try stderr.interface.flush();
            return 1;
        },
    }
    const found = git_release.parse(result.stdout()) orelse git_release.Version{ .major = 0, .minor = 0, .patch = 0 };
    if (found.atLeast(git_release.latest)) return 0;
    try stderr.interface.print(
        "relic compares against git {f} or newer (src/testing/git_release.zig `latest`), and the git the tests would run ({s}) is git {f}, older: run them with git {f} or newer\n",
        .{ git_release.latest, program, found, git_release.latest },
    );
    try stderr.interface.flush();
    return 1;
}
