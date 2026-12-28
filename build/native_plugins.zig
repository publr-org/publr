const std = @import("std");
const repository = @import("repository.zig");
const diagnostic = @import("diagnostic.zig");
const plugin_docs = @import("plugin_docs.zig");
const core = @import("core.zig");

pub const dir_default = "plugins";
/// As many as a site may have installed: translation plugins count too.
pub const plugins_max: u32 = 500;
pub const name_len_max: u32 = 64;

/// Which plugins are compiled in: every one (`.native = .all`) or those `publr.zon` names.
/// The rest are built for the sandbox. With no `publr.zon`, none are compiled in.
pub const Native = union(enum) {
    all,
    names: []const []const u8,
};

/// `publr.zon` beside the plugins folder, at the project's root:
/// `.plugins = .{ .native = .{ "blog" } }` or `.plugins = .{ .native = .all }`.
pub fn native_of(builder: *std.Build, plugins_dir: []const u8) Native {
    std.debug.assert(plugins_dir.len > 0);

    const root = std.fs.path.dirname(plugins_dir) orelse ".";
    const path = builder.pathJoin(&.{ root, "publr.zon" });
    const io = builder.graph.io;

    // Read while configuring: a changed list (a preset's) configures the build again.
    repository.read_under(builder, path, .file);
    const limit: std.Io.Limit = .limited(1 << 16);
    const handle = repository.dir(builder);
    const text = handle.readFileAllocOptions(io, path, builder.allocator, limit, .of(u8), 0) catch {
        return .{
            .names = &.{},
        };
    };
    const Listed = struct {
        plugins: struct {
            native: []const []const u8 = &.{},
        } = .{},
    };
    const Every = struct {
        plugins: struct {
            native: enum { all },
        },
    };
    // Strict: a misspelt field fails the build rather than compiling nothing in.
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const options: std.zon.parse.Options = .{
        .gpa = builder.allocator,
        .arena = builder.allocator,
        .source = text,
        .diagnostics = &diagnostics,
    };

    if (std.zon.parse.fromSlice(Listed, options)) |listed| {
        return .{
            .names = listed.plugins.native,
        };
    } else |_| {}

    _ = std.zon.parse.fromSlice(Every, options) catch {
        diagnostic.fail("{s}: `.plugins.native` is a list of plugin names, or `.all`", .{path});
    };

    return .all;
}

/// The plugins under `dir` that `native` compiles in, as the `native_plugins` module the
/// library imports. A name `publr.zon` lists that `dir` lacks fails the build.
pub fn add(builder: *std.Build, library: *std.Build.Module, dir: []const u8, native: Native) void {
    std.debug.assert(builder.root.sub_path.len == 0);
    std.debug.assert(library.root_source_file != null);

    var names_storage: [plugins_max][]const u8 = undefined;
    const names = compiled_in(builder, dir, native, &names_storage);
    const listing = builder.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;

    source.appendSlice(builder.allocator, "pub const all = .{\n") catch @panic("OOM");

    for (names) |name| {
        source.appendSlice(builder.allocator, builder.fmt("    @import(\"{s}\"),\n", .{name})) catch
            @panic("OOM");
    }

    source.appendSlice(builder.allocator, "};\n\npub const docs = .{\n") catch @panic("OOM");

    for (names) |name| {
        const line = builder.fmt("    @import(\"docs:{s}\"),\n", .{name});

        source.appendSlice(builder.allocator, line) catch @panic("OOM");
    }

    source.appendSlice(builder.allocator, "};\n") catch @panic("OOM");
    append_components(builder, &source, dir, names);

    const root = listing.add("plugins.zig", source.items);
    const plugins = builder.createModule(.{
        .root_source_file = root,
        .target = library.resolved_target,
        .optimize = library.optimize,
    });

    var modules: [plugins_max]*std.Build.Module = undefined;
    var docs_modules: [plugins_max]*std.Build.Module = undefined;

    for (names, 0..) |name, index| {
        const plugin = builder.createModule(.{
            .root_source_file = builder.path(builder.fmt("{s}/{s}/main.zig", .{ dir, name })),
            .target = library.resolved_target,
            .optimize = library.optimize,
        });

        plugin.addImport("publr", core.public_of(library));
        plugins.addImport(name, plugin);
        const docs = docs_module(builder, listing, dir, name);

        plugins.addImport(builder.fmt("docs:{s}", .{name}), docs);
        modules[index] = plugin;
        docs_modules[index] = docs;
    }

    add_interfaces(builder, library, dir, names, modules[0..names.len]);
    add_published(builder, library, listing, .{
        .names = names,
        .modules = modules[0..names.len],
        .docs = docs_modules[0..names.len],
    });
    library.addImport("native_plugins", plugins);
}

/// Each compiled-in plugin's published interface, imported under its name by every other
/// compiled-in plugin (`@import("payments")`): made from its declarations, it carries data
/// only (its contracts, its dimensions' wrappers), the same module `plugin build` writes for
/// an installed one. A plugin using it must name the owner in `depends_on` or
/// `compatible_with`; the SDK checks that.
const Compiled = struct {
    names: []const []const u8,
    modules: []const *std.Build.Module,
    docs: []const *std.Build.Module,
};

fn add_published(
    builder: *std.Build,
    library: *std.Build.Module,
    listing: *std.Build.Step.WriteFile,
    compiled: Compiled,
) void {
    std.debug.assert(compiled.names.len == compiled.modules.len);
    std.debug.assert(compiled.names.len == compiled.docs.len);

    for (compiled.names, compiled.modules, compiled.docs) |name, owner, owner_docs| {
        const source = builder.fmt(
            \\//! {s}'s published interface, made from its declarations.
            \\const core = @import("p");
            \\const Owner = core.plugin.Bind(@import("owner"), @import("owner_docs"));
            \\
            \\pub const interface: core.published.Interface = core.published.of(Owner);
            \\pub const contracts = core.published.contracts(interface){{}};
            \\
        , .{name});
        const published = builder.createModule(.{
            .root_source_file = listing.add(builder.fmt("published/{s}.zig", .{name}), source),
            .target = library.resolved_target,
            .optimize = library.optimize,
        });

        published.addImport("p", library);
        published.addImport("owner", owner);
        published.addImport("owner_docs", owner_docs);

        for (compiled.names, compiled.modules) |other, module| {
            if (!std.mem.eql(u8, other, name)) {
                module.addImport(name, published);
            }
        }
    }
}

/// Each compiled-in plugin's `components/*.publr`, the templates an app imports as
/// `plugin:<name>/<Component>`: `components`, their text read when the build is set up.
fn append_components(
    builder: *std.Build,
    source: *std.ArrayList(u8),
    dir: []const u8,
    names: []const []const u8,
) void {
    std.debug.assert(dir.len > 0);
    std.debug.assert(names.len <= plugins_max);

    const io = builder.graph.io;
    const arena = builder.allocator;

    source.appendSlice(arena, "\n/// The plugins' components, as `plugin:<name>/<Component>`.\n" ++
        "pub const components = [_]struct { plugin: []const u8, name: []const u8, " ++
        "text: []const u8 }{\n") catch @panic("OOM");

    for (names) |name| {
        const folder = builder.pathJoin(&.{ dir, name, "components" });
        var handle = repository.dir(builder).openDir(io, folder, .{
            .iterate = true,
        }) catch continue;
        defer handle.close(io);

        var entries = handle.iterate();

        repository.read_under(builder, folder, .folder);

        while (entries.next(io) catch @panic("components: reading the folder failed")) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".publr")) {
                continue;
            }

            const text = handle.readFileAlloc(io, entry.name, arena, .limited(1 << 20)) catch
                @panic("components: reading a component failed");

            repository.read_under(builder, builder.pathJoin(&.{ folder, entry.name }), .file);
            const component = entry.name[0 .. entry.name.len - ".publr".len];
            const line = builder.fmt("    .{{ .plugin = \"{s}\", .name = \"{s}\", " ++
                ".text = \"{f}\" }},\n", .{ name, component, std.zig.fmtString(text) });

            source.appendSlice(arena, line) catch @panic("OOM");
        }
    }

    source.appendSlice(arena, "};\n") catch @panic("OOM");
}

/// The plugin's doc comments as a module of their own, which the plugin never imports: the
/// registry pairs it with the plugin.
fn docs_module(
    builder: *std.Build,
    listing: *std.Build.Step.WriteFile,
    dir: []const u8,
    name: []const u8,
) *std.Build.Module {
    std.debug.assert(name.len > 0);
    std.debug.assert(dir.len > 0);

    const text = plugin_docs.source_of(builder, builder.fmt("{s}/{s}", .{ dir, name }), name);

    return builder.createModule(.{
        .root_source_file = listing.add(builder.fmt("docs/{s}.zig", .{name}), text),
    });
}

/// A plugin's own `interface.zig`, its operations' names and shapes, imported under its
/// name by its own files: `@import("newsletter")` inside newsletter. Another plugin never
/// imports it: it declares the contract it uses (`publr.remote.operation`), checked against
/// this one when both are compiled in, and when they are installed.
fn add_interfaces(
    builder: *std.Build,
    library: *std.Build.Module,
    dir: []const u8,
    names: []const []const u8,
    modules: []const *std.Build.Module,
) void {
    std.debug.assert(names.len == modules.len);

    for (names, 0..) |name, index| {
        const path = builder.fmt("{s}/{s}/interface.zig", .{ dir, name });

        repository.dir(builder).access(builder.graph.io, path, .{}) catch continue;

        const interface = builder.createModule(.{
            .root_source_file = builder.path(path),
            .target = library.resolved_target,
            .optimize = library.optimize,
        });

        interface.addImport("publr", core.public_of(library));

        modules[index].addImport(name, interface);
    }
}

/// Whether `name` is compiled in.
pub fn is_native(native: Native, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    return switch (native) {
        .all => true,
        .names => |names| for (names) |listed| {
            if (std.mem.eql(u8, listed, name)) {
                break true;
            }
        } else false,
    };
}

/// The `ui/` folders of the plugins `native` compiles in, relative to this repository:
/// their views lower with the admin's.
pub fn ui_dirs(builder: *std.Build, dir: []const u8, native: Native) []const []const u8 {
    std.debug.assert(dir.len > 0);

    var names_storage: [plugins_max][]const u8 = undefined;
    const names = compiled_in(builder, dir, native, &names_storage);
    var found: std.ArrayList([]const u8) = .empty;

    for (names) |name| {
        const ui = builder.pathJoin(&.{ dir, name, "ui" });
        var handle = repository.dir(builder).openDir(builder.graph.io, ui, .{}) catch continue;

        handle.close(builder.graph.io);
        found.append(builder.allocator, ui) catch @panic("OOM");
    }

    std.debug.assert(found.items.len <= names.len);

    return found.items;
}

/// The compiled-in plugins' names, beside their folders under `dir`.
pub fn names_of(builder: *std.Build, dir: []const u8, native: Native) []const []const u8 {
    std.debug.assert(dir.len > 0);

    var storage: [plugins_max][]const u8 = undefined;
    const names = compiled_in(builder, dir, native, &storage);
    const out = builder.allocator.dupe([]const u8, names) catch @panic("OOM");

    std.debug.assert(out.len == names.len);

    return out;
}

fn compiled_in(
    builder: *std.Build,
    dir: []const u8,
    native: Native,
    storage: *[plugins_max][]const u8,
) []const []const u8 {
    std.debug.assert(dir.len > 0);

    const found = discover(builder, dir, storage);

    if (native == .names) {
        for (native.names) |listed| {
            const present = for (found) |name| {
                if (std.mem.eql(u8, name, listed)) {
                    break true;
                }
            } else false;

            if (!present) {
                diagnostic.fail("publr.zon lists {s}, which {s} does not have", .{ listed, dir });
            }
        }
    }

    var count: u32 = 0;

    for (found) |name| {
        if (is_native(native, name)) {
            storage[count] = name;
            count += 1;
        }
    }

    return storage[0..count];
}

/// One test program per plugin with tests of its own, and one for every plugin's examples:
/// each program that runs operations compiles Publr with all the plugins again.
pub fn add_tests(
    builder: *std.Build,
    library: *std.Build.Module,
    test_step: *std.Build.Step,
    filters: []const []const u8,
) void {
    std.debug.assert(library.root_source_file != null);
    std.debug.assert(plugins_max > 0);

    const listing = library.import_table.get("native_plugins") orelse
        @panic("native plugins not added");
    var names: std.ArrayList([]const u8) = .empty;

    for (listing.import_table.keys(), listing.import_table.values()) |name, module| {
        if (std.mem.startsWith(u8, name, "docs:")) {
            continue;
        }

        const tests = builder.addTest(.{
            .root_module = module,
            .filters = filters,
        });

        test_step.dependOn(&builder.addRunArtifact(tests).step);
        names.append(builder.allocator, name) catch @panic("OOM");
    }

    if (names.items.len > 0) {
        const examples = examples_test(builder, library, names.items, filters);

        test_step.dependOn(&builder.addRunArtifact(examples).step);
    }
}

/// Every `Example:` of the plugins' operations, a test per plugin, each run against an empty
/// site with it.
fn examples_test(
    builder: *std.Build,
    library: *std.Build.Module,
    names: []const []const u8,
    filters: []const []const u8,
) *std.Build.Step.Compile {
    std.debug.assert(names.len > 0);
    std.debug.assert(names.len <= plugins_max);

    var source: std.ArrayList(u8) = .empty;

    source.appendSlice(builder.allocator, "const core = @import(\"p\");\n") catch @panic("OOM");

    for (names) |name| {
        source.appendSlice(builder.allocator, builder.fmt(
            \\
            \\test "every example of {s} runs against an empty site with it" {{
            \\    try core.sdk.testing.examples(core.registry, "{s}");
            \\}}
            \\
        , .{ name, name })) catch @panic("OOM");
    }

    const files = builder.addWriteFiles();
    const root = files.add("examples.zig", source.items);
    const module = builder.createModule(.{
        .root_source_file = root,
        .target = library.resolved_target,
        .optimize = library.optimize,
    });

    module.addImport("p", library);

    return builder.addTest(.{
        .name = "examples",
        .root_module = module,
        .filters = filters,
    });
}

pub fn discover(
    builder: *std.Build,
    dir: []const u8,
    storage: *[plugins_max][]const u8,
) []const []const u8 {
    std.debug.assert(storage.len == plugins_max);
    std.debug.assert(dir.len > 0);

    const io = builder.graph.io;
    var root = repository.dir(builder).openDir(io, dir, .{
        .iterate = true,
    }) catch {
        if (!std.mem.eql(u8, dir, dir_default)) {
            diagnostic.fail("-Dplugins: no folder at {s}", .{dir});
        }

        return &.{};
    };
    defer root.close(io);

    var iterator = root.iterate();
    var count: u32 = 0;

    // A plugin's folder added or removed configures the build again.
    repository.read_under(builder, dir, .folder);

    while (iterator.next(io) catch null) |entry| {
        // A link counts: a native plugins folder may gather plugins kept elsewhere. The main.zig
        // check below follows it, and skips a link to anything but a plugin's folder.
        const folder = entry.kind == .directory or entry.kind == .sym_link;

        if (!folder or !valid_name(entry.name)) {
            continue;
        }

        const main_path = builder.fmt("{s}/main.zig", .{entry.name});
        root.access(io, main_path, .{}) catch continue;

        if (count == plugins_max) {
            @panic("too many native plugins");
        }

        storage[count] = builder.dupe(entry.name);
        count += 1;
    }

    std.mem.sort([]const u8, storage[0..count], {}, less_than);

    return storage[0..count];
}

fn valid_name(name: []const u8) bool {
    std.debug.assert(name_len_max > 0);

    if (name.len == 0 or name.len > name_len_max) {
        return false;
    }

    std.debug.assert(name.len <= name_len_max);

    for (name) |char| {
        const ok = (char >= 'a' and char <= 'z') or (char >= '0' and char <= '9') or char == '_';

        if (!ok) {
            return false;
        }
    }

    return name[0] >= 'a' and name[0] <= 'z';
}

fn less_than(_: void, left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len > 0);
    std.debug.assert(right.len > 0);

    return std.mem.lessThan(u8, left, right);
}

/// After the install, on a native build: `publr check-plugins` notes each compiled-in
/// plugin's remote another compiled-in plugin switches off. A note, never a failure: the
/// remote is off at run time as an installed plugin's is.
pub fn add_check(
    builder: *std.Build,
    exe: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
) void {
    std.debug.assert(exe.kind == .exe);
    std.debug.assert(builder.root.sub_path.len == 0);

    if (!target.query.isNative()) {
        return;
    }

    const check = builder.addRunArtifact(exe);

    // Inherited, so a note reaches the terminal; a check would capture it and drop it.
    check.addArg("check-plugins");
    check.stdio = .inherit;
    builder.getInstallStep().dependOn(&check.step);
}
