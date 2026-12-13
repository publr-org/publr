const std = @import("std");
const repository = @import("repository.zig");
const core = @import("core.zig");
const sandboxed_plugins = @import("sandboxed_plugins.zig");

const own_dir = "scripts/parity/plugins";

/// Parity over the fixture build: core's operations, whatever the project compiles in.
pub fn add_check(
    builder: *std.Build,
    checks: @import("tests.zig").Tests,
    fixture_plugins: sandboxed_plugins.SandboxedPlugins,
) *std.Build.Step {
    const exe = checks.fixture_exe;
    const library = checks.fixture;

    std.debug.assert(builder.root.sub_path.len == 0);
    std.debug.assert(library.root_source_file != null);

    const parity = builder.addExecutable(.{
        .name = "parity",
        .root_module = entry(builder, library, fixture_plugins),
    });

    const run = builder.addRunArtifact(parity);

    run.addArtifactArg(exe);
    run.addArg(repository.path(builder, ".zig-cache/parity"));
    run.addPassthruArgs();
    run.has_side_effects = true;
    // The official plugins listed from a fixture, never the plugin server: no network.
    run.setEnvironmentVariable(
        "PUBLR_PLUGIN_CATALOG",
        repository.path(builder, "scripts/parity/catalog"),
    );

    std.debug.assert(run.argv.items.len >= 3);

    return &run.step;
}

pub fn add_tests(
    builder: *std.Build,
    library: *std.Build.Module,
    test_step: *std.Build.Step,
    fixture_plugins: sandboxed_plugins.SandboxedPlugins,
) void {
    std.debug.assert(builder.root.sub_path.len == 0);
    std.debug.assert(library.root_source_file != null);

    const tests = builder.addTest(.{
        .root_module = entry(builder, library, fixture_plugins),
    });

    test_step.dependOn(&builder.addRunArtifact(tests).step);
}

/// The parity tool, with the fixture plugins its world installs.
fn entry(
    builder: *std.Build,
    library: *std.Build.Module,
    fixture_plugins: sandboxed_plugins.SandboxedPlugins,
) *std.Build.Module {
    std.debug.assert(fixture_plugins.names.len == fixture_plugins.files.len);

    const module = core.add_entry(builder, "scripts/parity.zig", library);
    // What only an example names, kept from every other check that installs the fixtures.
    const own = sandboxed_plugins.add(builder, fixture_plugins.publr, own_dir);

    for ([_]sandboxed_plugins.SandboxedPlugins{ fixture_plugins, own }) |built| {
        for (built.names, built.files) |name, file| {
            module.addAnonymousImport(builder.fmt("sandboxed_plugin_{s}", .{name}), .{
                .root_source_file = file,
            });
        }
    }

    return module;
}
