//! A template's import of a component: a `.publr` template or a PJSX component, bound to
//! the capitalized name its markup calls it by. Helper modules (`.js`, `.ts`) are imported
//! by the JavaScript program itself.

const std = @import("std");
const compile = @import("compile.zig");
const expression = @import("expression.zig");
const imports = @import("imports.zig");

const Compiler = compile.Compiler;
const Error = compile.Error;

/// `import Base from '../layouts/base.publr';`
pub fn component(compiler: *Compiler, line: []const u8) Error!void {
    std.debug.assert(std.mem.startsWith(u8, line, "import "));

    const from = std.mem.indexOf(u8, line, " from ") orelse {
        return compiler.fail("unsupported import: {s}", .{line});
    };
    const local_name = std.mem.trim(u8, line["import ".len..from], " \t");
    var spec = std.mem.trim(u8, line[from + " from ".len ..], " \t");

    if (std.mem.endsWith(u8, spec, ";")) {
        spec = std.mem.trim(u8, spec[0 .. spec.len - 1], " \t");
    }

    const quoted = spec.len >= 2 and (spec[0] == '\'' or spec[0] == '"') and
        spec[spec.len - 1] == spec[0];

    if (!quoted) {
        return compiler.fail("unsupported import: {s}", .{line});
    }

    const quoted_path = spec[1 .. spec.len - 1];

    // A plugin's interactive component: `plugin:<plugin>/<Component>.ptsx`, placed by name.
    const plugin_interactive = std.mem.startsWith(u8, quoted_path, imports.plugin_prefix) and
        std.mem.endsWith(u8, quoted_path, ".ptsx");

    if (plugin_interactive) {
        return import_pjsx(compiler, local_name, quoted_path);
    }

    // A plugin's component is named without its extension: `plugin:cart/MiniCart`.
    const named = imports.plugin_component(compiler.arena, quoted_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return compiler.fail(
            "a plugin's component is plugin:<plugin>/<Component>: {s}",
            .{quoted_path},
        ),
    };
    const path = named orelse quoted_path;

    const capitalized = expression.is_identifier(local_name) and std.ascii.isUpper(local_name[0]);

    if (!capitalized) {
        return compiler.fail("imports bind a capitalized component name: {s}", .{line});
    }

    if (std.mem.endsWith(u8, path, ".ptsx") or std.mem.endsWith(u8, path, ".pjsx")) {
        return import_pjsx(compiler, local_name, path);
    }

    if (!std.mem.endsWith(u8, path, ".publr")) {
        return compiler.fail(
            "only .publr templates and .ptsx components are importable: {s}",
            .{path},
        );
    }

    const folder = compiler.context.options.folder;
    const importer = compiler.template.rel;
    const resolved = imports.resolve(compiler.arena, importer, path, folder) catch |err| {
        if (err == error.Unsupported) {
            return compiler.fail("import of {s} leaves the project's apps folder", .{path});
        }

        return err;
    };

    for (compiler.context.templates, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate.rel, resolved)) {
            try compiler.imports.append(compiler.arena, .{
                .local = local_name,
                .index = @intCast(index),
            });

            return;
        }
    }

    return compiler.fail("import of {s} — no such template ({s})", .{ path, resolved });
}

/// A PJSX component: not a template but a module the PJSX toolchain lowered, called
/// from here. Resolved by file stem, because where the `.ptsx` sits on disk is that
/// toolchain's business.
fn import_pjsx(compiler: *Compiler, local_name: []const u8, path: []const u8) Error!void {
    std.debug.assert(local_name.len > 0);

    const stem = compile.file_stem(path);
    const components = compiler.context.options.pjsx;

    for (components, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate.name, stem)) {
            try compiler.imports.append(compiler.arena, .{
                .local = local_name,
                .pjsx = @intCast(index),
            });

            return;
        }
    }

    if (components.len == 0) {
        return compiler.fail(
            "import of {s} — this app has no PJSX components (nothing was compiled for it)",
            .{path},
        );
    }

    return compiler.fail("import of {s} — no PJSX component named {s}", .{ path, stem });
}
