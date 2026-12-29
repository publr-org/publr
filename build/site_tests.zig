//! The runner of sites' tests (`src/site_tests.zig`) as a program of its own, for work on it.

const std = @import("std");

pub fn add(
    builder: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    std.debug.assert(builder.root.sub_path.len == 0);

    const module = runner_module(builder, "src/site_tests.zig", target, optimize);

    const exe = builder.addExecutable(.{
        .name = "publr-site-tests",
        .root_module = module,
    });
    const step = builder.step("site-tests", "Build the site test runner on its own");

    step.dependOn(&builder.addInstallArtifact(exe, .{}).step);

    const tests = builder.addTest(.{
        .root_module = module,
    });

    builder.step("test-site-tests", "Check the site test runner").dependOn(
        &builder.addRunArtifact(tests).step,
    );
}

/// The runner on its own test pages in a real browser, and the walkthrough of a run walked by
/// it, and the block editor drawn and used: skipped, and said, where there is no browser.
pub fn add_browser_check(
    builder: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Step {
    std.debug.assert(builder.root.sub_path.len == 0);

    const module = runner_module(builder, "src/site_tests/check.zig", target, optimize);

    const exe = builder.addExecutable(.{
        .name = "publr-site-tests-check",
        .root_module = module,
    });
    const run = builder.addRunArtifact(exe);

    run.addDirectoryArg(builder.path("fixtures/site_tests"));
    run.addDirectoryArg(builder.dependency("publr_editor", .{}).namedLazyPath("site"));
    _ = run.addOutputDirectoryArg("results");
    // A browser and the pages it is shown are not inputs the cache can see.
    run.has_side_effects = true;

    const step = builder.step(
        "test-site-tests-browser",
        "The site test runner on its own pages in a browser, its walkthrough, and the block editor",
    );

    step.dependOn(&run.step);

    return step;
}

/// The runner's code, from `root`, with the JavaScript engine and the parser it reads tests with.
fn runner_module(
    builder: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const module = builder.createModule(.{
        .root_source_file = builder.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    @import("javascript.zig").add(builder, module);

    const parser = builder.dependency("pjsx", .{
        .target = target,
        .optimize = optimize,
    });

    module.addImport("pjsx_syntax", builder.createModule(.{
        .root_source_file = parser.path("src/syntax.zig"),
        .target = target,
        .optimize = optimize,
    }));

    return module;
}
