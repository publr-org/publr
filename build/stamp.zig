//! What `publr --version` says past the version. A release is built with `-Drelease` and
//! prints its version alone (`publr 0.10.0`); any other build adds `+dev.` and the commit
//! it was built from (`publr 0.9.1+dev.827fa6cb`), the version being the release it started
//! from: a report then tells a work in progress from the release it carries the number of.
const std = @import("std");

/// `-Drelease`, read once, before any module is made.
pub fn release_of(builder: *std.Build) bool {
    std.debug.assert(builder.root.sub_path.len == 0);

    return builder.option(
        bool,
        "release",
        "A release build: `--version` prints the version alone, with no `+dev.<commit>`",
    ) orelse false;
}

/// `version_options` on `module`: `stamp`, empty for a release.
pub fn add(builder: *std.Build, module: *std.Build.Module, release: bool) void {
    std.debug.assert(module.root_source_file != null);

    const options = builder.addOptions();
    const stamp = if (release) "" else builder.fmt("+dev.{s}", .{commit_of(builder)});

    options.addOption([]const u8, "stamp", stamp);
    module.addImport("version_options", options.createModule());
}

/// The commit checked out, short; `unknown` outside a git checkout.
fn commit_of(builder: *std.Build) []const u8 {
    std.debug.assert(builder.root.sub_path.len == 0);

    const root = @import("repository.zig").path(builder, ".");
    var code: u8 = 0;
    // Dropped error: a build outside a git checkout still builds.
    const output = builder.runAllowFail(
        &.{ "git", "-C", root, "rev-parse", "--short=8", "HEAD" },
        &code,
        .ignore,
    ) catch return "unknown";
    const commit = std.mem.trim(u8, output, " \n\r");

    return if (commit.len > 0) commit else "unknown";
}
