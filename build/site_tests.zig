//! The runner of sites' tests (`src/site_tests.zig`) as a program of its own, for work on it.

const std = @import("std");

pub fn add(
    builder: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    std.debug.assert(builder.root.sub_path.len == 0);

    const module = builder.createModule(.{
        .root_source_file = builder.path("src/site_tests.zig"),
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
