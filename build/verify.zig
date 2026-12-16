const std = @import("std");
const browser = @import("browser.zig");
const core = @import("core.zig");
const smoke = @import("smoke.zig");
const parity = @import("parity.zig");
const hook = @import("hook.zig");
const tidy = @import("tidy.zig");
const wasm = @import("wasm.zig");
const tests = @import("tests.zig");
const sandboxed_plugins = @import("sandboxed_plugins.zig");
const native_plugins = @import("native_plugins.zig");
const two_mode = @import("two_mode.zig");

pub const Parts = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    from: core.Sources,
    exe: *std.Build.Step.Compile,
    checks: tests.Tests,
    fixture_plugins: sandboxed_plugins.SandboxedPlugins,
    fmt: *std.Build.Step,
};

/// `check`: formatting and tidy alone, in seconds, on every push.
/// `verify`: core's tests, formatting and tidy, one compile of the core, for every change.
/// `verify-full`: every gate check, each of which builds Publr its own way, before a commit.
/// CI runs the same checks one named step at a time, so the first failure ends the run.
pub fn add(builder: *std.Build, parts: Parts) void {
    std.debug.assert(builder.root.sub_path.len == 0);
    std.debug.assert(parts.fixture_plugins.names.len > 0);

    const tidy_check = tidy.add_check(builder);
    const slim = builder.step("verify", "Core's tests, formatting and tidy: the quick check");
    const full = builder.step("verify-full", "Run every gate check");

    const check = builder.step("check", "Formatting and tidy, without building Publr");

    check.dependOn(parts.fmt);
    check.dependOn(tidy_check);
    slim.dependOn(parts.checks.core);
    slim.dependOn(parts.fmt);
    slim.dependOn(tidy_check);

    // The test runner in a real browser: passes, and says so, where there is none.
    const site_tests_browser = @import("site_tests.zig").add_browser_check(
        builder,
        parts.target,
        parts.optimize,
    );

    slim.dependOn(site_tests_browser);

    if (project_plugins(builder, parts)) |both| {
        slim.dependOn(both);
        full.dependOn(both);
    }

    const wasm_step = wasm.add_check(builder, parts.from);

    full.dependOn(parts.checks.step);
    full.dependOn(site_tests_browser);
    full.dependOn(wasm_step);
    builder.step("wasm", "Build Publr for the browser's WebAssembly").dependOn(wasm_step);
    full.dependOn(parts.fmt);
    full.dependOn(tidy_check);

    const both_ways = two_mode.add_check(
        builder,
        parts.target,
        parts.optimize,
        parts.from,
        parts.fixture_plugins,
    );

    const smoke_step = smoke.add_check(
        builder,
        parts.checks.fixture_exe,
        parts.exe,
        parts.fixture_plugins.file_of("greeter"),
        both_ways.native,
        parts.fixture_plugins.file_of("postcard"),
    );

    full.dependOn(both_ways.step);
    full.dependOn(smoke_step);
    builder.step("smoke", "Drive the built Publr through every entry point").dependOn(smoke_step);

    const parity_step = parity.add_check(builder, parts.checks, parts.fixture_plugins);
    const browser_step = browser.add_step(builder, parts.from);

    full.dependOn(parity_step);
    full.dependOn(@import("upgrade.zig").add(builder, parts.exe));
    full.dependOn(browser_step);
    builder.step("parity", "Run every printed example").dependOn(parity_step);

    full.dependOn(hook.add_check(builder, parts.checks.fixture_exe, browser_step));
}

/// The plugins under `-Dplugins` beside a project (`-Dplugins=../plugins`): every one compiled
/// in, and each `publr.zon` leaves out of the binary built for the sandbox too, so a plugin is
/// checked every way it may run. Null when the folder holds none, as Publr's own has.
fn project_plugins(builder: *std.Build, parts: Parts) ?*std.Build.Step {
    std.debug.assert(parts.from.plugins_dir.len > 0);

    const built = sandboxed_plugins.add(builder, parts.exe, parts.from.plugins_dir);

    if (built.names.len == 0) {
        return null;
    }

    const step = builder.step(
        "project-plugins",
        "Build every plugin under -Dplugins compiled in, and each for the sandbox",
    );

    for (built.names, built.files) |name, file| {
        if (!native_plugins.is_native(parts.from.native, name)) {
            file.addStepDependencies(step);
        }
    }

    var every = parts.from;

    every.native = .all;

    const module = core.add_module(builder, parts.target, parts.optimize, every);
    const compiled = builder.addExecutable(.{
        .name = "publr-project-plugins",
        .root_module = core.add_entry(builder, "src/main.zig", module),
    });

    step.dependOn(&compiled.step);

    return step;
}
