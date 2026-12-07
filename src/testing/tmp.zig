//! Test-only: a test's temporary directory held by one owner.

const std = @import("std");
const aegis = @import("aegis");

/// A test's temporary directory with its one owner, which closes it and
/// removes it once (`std.testing.TmpDir.cleanup`): what a test fixture
/// keeping one holds, as a struct keeping an open directory holds
/// `fs.OwnedDir`.
pub const Owned = aegis.own.Owned(std.testing.TmpDir, std.testing.TmpDir.cleanup);
