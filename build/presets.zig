const std = @import("std");

/// `presets -- <publr> <work dir>` (`scripts/presets.zig`), for the Release workflow: every
/// preset applied to a fresh site with the marketplace's plugins, failing when a content type
/// or settings field it assumes of them is missing.
pub fn add(builder: *std.Build) void {
    std.debug.assert(builder.root.sub_path.len == 0);

    const script = builder.addExecutable(.{
        .name = "presets",
        .root_module = builder.createModule(.{
            .root_source_file = builder.path("scripts/presets.zig"),
            .target = builder.graph.host,
            .optimize = .debug,
        }),
    });
    const run = builder.addRunArtifact(script);

    run.addPassthruArgs();
    run.has_side_effects = true;
    builder.step("presets", "Apply every preset with the marketplace's plugins; check them")
        .dependOn(&run.step);
}
