const std = @import("std");
const vendors = @import("vendors.zig");

/// `zig build shop-size -- make --out <folder>`: the generated shop (`scripts/shop_size.zig`),
/// built fast whatever `-Doptimize` says, since it draws thousands of pictures, and
/// safe, so a fault in it says where.
pub fn add_step(builder: *std.Build, target: std.Build.ResolvedTarget) void {
    std.debug.assert(builder.root.sub_path.len == 0);

    const tool = builder.addExecutable(.{
        .name = "shop-size",
        .root_module = module_of(builder, target, .ReleaseSafe),
    });
    const run = builder.addRunArtifact(tool);
    const tests = builder.addTest(.{
        .root_module = module_of(builder, target, .Debug),
    });

    run.addPassthruArgs();
    run.setCwd(builder.path("."));
    run.has_side_effects = true;

    std.debug.assert(run.argv.items.len > 0);

    const make = builder.step("shop-size", "Make a shop the size of a real one, from a seed");

    make.dependOn(&run.step);
    builder.step("shop-size-test", "The shop generator's tests").dependOn(
        &builder.addRunArtifact(tests).step,
    );
}

fn module_of(
    builder: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    std.debug.assert(builder.root.sub_path.len == 0);

    const image = builder.createModule(.{
        .root_source_file = builder.path("src/lib/image.zig"),
        .target = target,
        .optimize = optimize,
    });
    const module = builder.createModule(.{
        .root_source_file = builder.path("scripts/shop_size.zig"),
        .target = target,
        .optimize = optimize,
    });

    vendors.add_image_api(builder, image);
    image.linkLibrary(vendors.add_library(builder, target));
    module.addImport("image", image);

    std.debug.assert(module.import_table.count() == 1);

    return module;
}
