//! The admin's `.ptsx → Zig` build, on the PJSX compiler's `zig` target. Run by
//! `zig build` as a host tool:
//!
//!     pjsx_gen <ui_dir> <components_dir> <icons_dir> <out_dir> [<plugin_ui_dir> ...]
//!
//! Compiles every `.ptsx` under `<ui_dir>` (`layouts/`, `pages/`, `components/`),
//! then every design-system component those reach through their imports
//! (`@publr/ui/<Name>.ptsx`, resolved by file stem under `<components_dir>/<Family>/`),
//! and an icon sprite holding every icon the compiled set names. The whole set
//! lowers as one program into `<out_dir>`: `<Name>.zig` per module, `views.zig`,
//! `classes.txt` (the JIT's manifest) and `stores.js`, and a stand-in per component an
//! installed plugin's view may have the host draw (`standins/`). Anything that does not
//! resolve or lower fails the build by name.
//!
//! `--plugin` with one `<plugin_ui_dir>`: an installed plugin's views. The same program, but
//! only the plugin's modules are written, with their own `views.zig` and the stand-ins beside
//! them, and no engine: its expressions are lowered or refused.
const std = @import("std");
const pjsx = @import("pjsx");
const request = @import("request");
const layouts = @import("pjsx_gen/layouts.zig");
const installed = @import("pjsx_gen/installed.zig");
const script = @import("pjsx_gen/script.zig");

const Module = pjsx.compiler.ModuleIR;
/// Stands for the render runtime's node while the request's fields are read.
const ShapeNode = struct {
    render_fn: ?*const anyopaque,
};

const file_bytes_max = 4 << 20;
/// Every design-system file (281 on 2026-10-22, all compiled for installed plugins' views),
/// the admin's views and every compiled-in plugin's, with room to grow.
const modules_max: u32 = 1024;
const icons_max: u32 = 128;
const plugin_dirs_max: u32 = 64;
const runtime_import = "publr-jsx";
/// The design-system Button's loading spinner: always in the sprite.
const icon_always = "sync";
/// The one module the tool writes itself, after the closure names its icons.
const sprite_stem = "IconSprite";

const Set = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    engine: bool,
    modules: std.ArrayList(*const Module) = .empty,
    sources: std.ArrayList([]const u8) = .empty,
    /// Whose words each module's messages are, beside it: the core's (`publr`) for the
    /// admin's and the design system's, a plugin's name for its own.
    domains: std.ArrayList([]const u8) = .empty,
    /// Design-system components by file stem: `Button` → `Button/Button.ptsx`.
    components: std.StringHashMapUnmanaged([]const u8) = .empty,
    components_dir: std.Io.Dir,
    components_dir_path: []const u8,
    /// The admin's views as a compiled-in plugin's views import them:
    /// `@publr/admin/Layout.ptsx`.
    admin_views: std.ArrayList(pjsx.FileResolver.Import) = .empty,
    /// The admin's layouts and components, by stem: with the design system, what an installed
    /// plugin's view may have the host draw. Its pages are its own.
    admin_parts: std.ArrayList([]const u8) = .empty,
    /// `--plugin`: an installed plugin's views, its modules by component name; empty for the
    /// admin's build.
    own: std.ArrayList([]const u8) = .empty,
    plugin: bool = false,
    /// `--script`: the render as JavaScript, for a host with no compiler.
    script: bool = false,
    /// How many modules the ui folder itself holds: the components a page may place.
    placeable: u32 = 0,

    /// The domain of the module compiled from `filename`; the core's for none.
    fn domain_of(set: *const Set, filename: []const u8) []const u8 {
        std.debug.assert(set.domains.items.len == set.modules.items.len);

        for (set.modules.items, set.domains.items) |module, domain| {
            if (std.mem.eql(u8, module.filename, filename)) {
                return domain;
            }
        }

        return core_domain;
    }

    fn compile(set: *Set, source: []const u8, label: []const u8, domain: []const u8) !void {
        std.debug.assert(label.len > 0);
        std.debug.assert(domain.len > 0);

        if (set.modules.items.len >= modules_max) {
            return report(error.TooManyModules, label);
        }

        var imports: std.ArrayList(pjsx.FileResolver.Import) = .empty;
        var iterator = set.components.iterator();

        while (iterator.next()) |entry| {
            try imports.append(set.arena, .{
                .specifier = try std.fmt.allocPrint(set.arena, "@publr/ui/{s}.ptsx", .{
                    entry.key_ptr.*,
                }),
                .filename = try std.fs.path.join(set.arena, &.{
                    set.components_dir_path,
                    entry.value_ptr.*,
                }),
            });
        }

        try imports.appendSlice(set.arena, set.admin_views.items);

        var resolver = pjsx.FileResolver{
            .io = set.io,
            .imports = imports.items,
        };
        const module = pjsx.compiler.createPjsxModule(
            set.arena,
            source,
            label,
            .{
                .resolver = resolver.resolver(),
                .domain = domain,
            },
        ) catch |err| {
            return report(err, label);
        };
        try set.modules.append(set.arena, module);
        try set.sources.append(set.arena, source);
        try set.domains.append(set.arena, domain);
    }

    fn has(set: *const Set, stem: []const u8) bool {
        std.debug.assert(stem.len > 0);
        std.debug.assert(set.modules.items.len == set.sources.items.len);

        for (set.modules.items) |module| {
            if (std.mem.eql(u8, module.component.name, stem)) {
                return true;
            }

            if (std.mem.eql(u8, stem_of(module.filename), stem)) {
                return true;
            }
        }

        return false;
    }
};

pub fn main(init: std.process.Init) u8 {
    std.debug.assert(modules_max > icons_max);

    return run(init) catch |err| {
        if (err == error.Pjsx) {
            std.debug.print("pjsx_gen: {s}\n", .{pjsx.lastError()});
        } else if (err != error.Failed) {
            std.debug.print("pjsx_gen: {s}\n", .{@errorName(err)});
        }

        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.next();
    var first = args.next() orelse return usage();
    var given: Args = .{
        .ui_dir = "",
        .components_dir = "",
        .icons_dir = "",
        .out_dir = "",
    };

    // The views run their compiled expressions through the request's engine.
    given.engine = std.mem.eql(u8, first, "--engine");

    if (given.engine) {
        first = args.next() orelse return usage();
    }

    // An installed plugin's views: only its own modules are written, beside stand-ins.
    given.plugin = std.mem.eql(u8, first, "--plugin");

    if (given.plugin) {
        first = args.next() orelse return usage();
    }

    // The render as JavaScript, beside the browser's stores, for a host with no compiler.
    given.script = std.mem.eql(u8, first, "--script");

    if (given.script) {
        first = args.next() orelse return usage();
    }

    // The admin's build: every design-system component, for installed plugins' views.
    given.all_components = std.mem.eql(u8, first, "--all-components");

    if (given.all_components) {
        first = args.next() orelse return usage();
    }

    given.ui_dir = first;
    given.components_dir = args.next() orelse return usage();
    given.icons_dir = args.next() orelse return usage();
    given.out_dir = args.next() orelse return usage();

    var plugin_dirs: std.ArrayList([]const u8) = .empty;

    while (args.next()) |plugin_dir| {
        if (plugin_dirs.items.len == plugin_dirs_max or plugin_dir.len == 0) {
            return usage();
        }

        try plugin_dirs.append(arena, plugin_dir);
    }

    given.plugin_dirs = plugin_dirs.items;

    std.debug.assert(given.plugin_dirs.len <= plugin_dirs_max);

    generate(arena, init.io, given) catch |err| switch (err) {
        error.Usage => return usage(),
        else => return err,
    };

    return 0;
}

/// What a lowering is asked: the admin's views, the design system and the icons it reads,
/// where it writes, the compiled-in plugins' views, or with `plugin` one installed plugin's.
pub const Args = struct {
    ui_dir: []const u8,
    components_dir: []const u8,
    icons_dir: []const u8,
    out_dir: []const u8,
    plugin_dirs: []const []const u8 = &.{},
    engine: bool = false,
    plugin: bool = false,
    /// Every design-system component, reached by a view or not: only the admin's build, whose
    /// binary draws them for installed plugins. An app's build compiles what it reaches, so its
    /// stylesheet carries only those.
    all_components: bool = false,
    /// The render as JavaScript (`render.js`) and the components a page may place
    /// (`components.json`), beside the stores and the classes: no Zig.
    script: bool = false,
};

/// The lowering: `zig build`'s, through `main`, and `publr plugin build`'s, in its process.
/// A source that does not resolve or lower fails it by name, printed as it goes.
pub fn generate(arena: std.mem.Allocator, io: std.Io, given: Args) !void {
    const paths = [_][]const u8{
        given.ui_dir,
        given.components_dir,
        given.icons_dir,
        given.out_dir,
    };

    for (paths) |path| {
        if (path.len == 0) {
            return error.Usage;
        }
    }

    if (given.plugin and given.plugin_dirs.len != 1) {
        return error.Usage;
    }

    const cwd = std.Io.Dir.cwd();
    var set: Set = .{
        .arena = arena,
        .io = io,
        .engine = given.engine and !given.plugin,
        .plugin = given.plugin,
        .script = given.script,
        .components_dir_path = given.components_dir,
        .components_dir = try cwd.openDir(io, given.components_dir, .{
            .iterate = true,
        }),
    };
    defer set.components_dir.close(io);

    try index_components(&set);
    try compile_ui(&set, given.ui_dir, .admin);
    set.placeable = @intCast(set.modules.items.len);

    if (set.modules.items.len == 0) {
        return report(error.NoModules, given.ui_dir);
    }

    for (given.plugin_dirs) |plugin_dir| {
        const before = set.modules.items.len;

        try compile_ui(&set, plugin_dir, .plugin);

        for (set.modules.items[before..]) |module| {
            try set.own.append(arena, module.component.name);
        }
    }

    if (given.all_components and !given.plugin) {
        try compile_all_components(&set);
    }

    try compile_imports(&set);

    const admin_dir: []const []const u8 = &.{given.ui_dir};
    const ui_dirs = try std.mem.concat(arena, []const u8, &.{ admin_dir, given.plugin_dirs });

    try compile_sprite(&set, ui_dirs, given.icons_dir);
    try cwd.createDirPath(io, given.out_dir);
    var out_dir = try cwd.openDir(io, given.out_dir, .{});
    defer out_dir.close(io);
    try lower(&set, out_dir);

    std.debug.assert(set.modules.items.len > 0);
}

/// Every `<Family>/<Name>.ptsx` under the design system, by stem.
fn index_components(set: *Set) !void {
    std.debug.assert(set.components.count() == 0);
    std.debug.assert(set.modules.items.len == 0);

    var walker = try set.components_dir.walk(set.arena);
    defer walker.deinit();

    while (try walker.next(set.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ptsx")) {
            continue;
        }

        const stem = try set.arena.dupe(u8, stem_of(entry.basename));
        const path = try set.arena.dupe(u8, entry.path);

        try index_entry(set, stem, path);

        // A file may export a component under another name (`Sidebar.ptsx` exports
        // `SidebarRail`), and imports name components: index that name too.
        const source = try set.components_dir.readFileAlloc(
            set.io,
            path,
            set.arena,
            .limited(file_bytes_max),
        );

        if (exported_component(source)) |name| {
            try index_entry(set, try set.arena.dupe(u8, name), path);
        }
    }
}

/// `Family/Family.ptsx` wins a stem; a sibling variant (`Family.next.ptsx`) never
/// displaces it, and a name already mapped keeps its first file.
fn index_entry(set: *Set, key: []const u8, path: []const u8) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(path.len > 0);

    const slot = try set.components.getOrPut(set.arena, key);

    if (slot.found_existing and !is_canonical(path, key)) {
        return;
    }

    slot.value_ptr.* = path;
}

/// The name after the first `export function`, which is the module's component.
fn exported_component(source: []const u8) ?[]const u8 {
    std.debug.assert(source.len > 0);

    const marker = "export function ";
    const at = std.mem.indexOf(u8, source, marker) orelse return null;
    const rest = source[at + marker.len ..];
    var end: usize = 0;

    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) {
        end += 1;
    }

    std.debug.assert(end <= rest.len);

    return if (end > 0) rest[0..end] else null;
}

/// The admin's own views, or a compiled-in plugin's: every `.ptsx` under `ui_dir`, in path
/// order so the output is deterministic. A module is named by its file stem, so the folder
/// is organisation only, and a plugin's stem may not be one the admin or another plugin
/// has. The admin's are what plugins import as `@publr/admin/<Stem>.ptsx`.
fn compile_ui(set: *Set, ui_dir_path: []const u8, owner: enum { admin, plugin }) !void {
    std.debug.assert(ui_dir_path.len > 0);

    const domain = if (owner == .plugin or set.script) owner_of(ui_dir_path) else core_domain;
    std.debug.assert((owner == .admin) == (set.modules.items.len == 0));

    var ui_dir = try std.Io.Dir.cwd().openDir(set.io, ui_dir_path, .{
        .iterate = true,
    });
    defer ui_dir.close(set.io);

    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try ui_dir.walk(set.arena);
    defer walker.deinit();

    while (try walker.next(set.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".ptsx")) {
            try paths.append(set.arena, try set.arena.dupe(u8, entry.path));
        }
    }

    std.mem.sort([]const u8, paths.items, {}, less_than);

    for (paths.items) |path| {
        const source = try ui_dir.readFileAlloc(set.io, path, set.arena, .limited(file_bytes_max));
        const label = try std.fs.path.join(set.arena, &.{ ui_dir_path, path });
        const stem = stem_of(path);

        if (owner == .plugin and (set.has(stem) or set.components.contains(stem))) {
            std.debug.print("pjsx_gen: {s}: the view {s} is already the admin's or the " ++
                "design system's; name it after the plugin\n", .{ label, stem });

            return error.Failed;
        }

        if (owner == .admin and !std.mem.startsWith(u8, path, "pages")) {
            try set.admin_parts.append(set.arena, stem);
        }

        if (owner == .admin) {
            try set.admin_views.append(set.arena, .{
                .specifier = try std.fmt.allocPrint(set.arena, "@publr/admin/{s}.ptsx", .{stem}),
                .filename = label,
            });
        }

        try set.compile(source, label, domain);
    }
}

/// The core's words: the admin's views, the design system.
const core_domain = "publr";

/// Whose words the views in `dir` are: the folder holding it (`orders/ui` is `orders`'s,
/// `shop/interactive` the app `shop`'s).
fn owner_of(dir: []const u8) []const u8 {
    std.debug.assert(dir.len > 0);

    const trimmed = std.mem.trimEnd(u8, dir, "/");
    const parent = std.fs.path.dirname(trimmed) orelse ".";
    const name = std.fs.path.basename(parent);

    return if (name.len == 0 or std.mem.eql(u8, name, ".")) core_domain else name;
}

/// The import closure: every value import that is not the runtime must be a compiled
/// module; a design-system stem that is not yet compiled is compiled now, and the loop
/// runs until nothing new appears.
fn compile_imports(set: *Set) !void {
    std.debug.assert(set.modules.items.len > 0);

    if (set.components.count() == 0) {
        return report(error.NoComponents, set.components_dir_path);
    }

    var next: u32 = 0;

    while (next < set.modules.items.len) : (next += 1) {
        const module = set.modules.items[next];

        for (module.component.imports) |import| {
            if (is_runtime(import.source) or !imports_values(import)) {
                continue;
            }

            const stem = stem_of(import.source);

            if (set.has(stem) or std.mem.eql(u8, stem, sprite_stem)) {
                continue;
            }

            // A plugin's view placing one of its interactive components
            // (`../interactive/AddressBook.ptsx`): compiled from beside the view.
            if (try compile_beside(set, module.filename, import.source)) {
                continue;
            }

            const path = set.components.get(stem) orelse {
                std.debug.print("pjsx_gen: {s} imports \"{s}\", which is neither a view " ++
                    "nor a design-system component\n", .{ module.component.name, import.source });

                return error.UnresolvedImport;
            };

            try compile_component(set, stem, path);
        }
    }
}

/// The module `source` names relative to the one at `importer` (`../interactive/X.ptsx`),
/// compiled; false when it is no file of the plugin's `interactive/`.
fn compile_beside(set: *Set, importer: []const u8, source: []const u8) !bool {
    std.debug.assert(importer.len > 0);
    std.debug.assert(source.len > 0);

    const relative = std.mem.startsWith(u8, source, "./") or std.mem.startsWith(u8, source, "../");

    if (!relative or !std.mem.endsWith(u8, source, ".ptsx")) {
        return false;
    }

    const dir = std.fs.path.dirname(importer) orelse ".";
    const path = try std.fs.path.resolve(set.arena, &.{ dir, source });
    const folder = std.fs.path.basename(std.fs.path.dirname(path) orelse "");

    if (!std.mem.eql(u8, folder, "interactive")) {
        return false;
    }

    const limit: std.Io.Limit = .limited(file_bytes_max);
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(set.io, path, set.arena, limit) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    // The importer's words: a plugin's view places its own interactive component.
    try set.compile(text, path, set.domain_of(importer));

    // The plugin's own, as its views are: lowered with them, its store in theirs.
    if (set.plugin) {
        const added = set.modules.items[set.modules.items.len - 1];

        try set.own.append(set.arena, added.component.name);
    }

    return true;
}

/// One design-system component, marked for the audit outline.
fn compile_component(set: *Set, stem: []const u8, path: []const u8) !void {
    std.debug.assert(stem.len > 0);
    std.debug.assert(path.len > 0);

    const source = try set.components_dir.readFileAlloc(
        set.io,
        path,
        set.arena,
        .limited(file_bytes_max),
    );
    const marked = try mark_design_system(set.arena, source, stem);
    const label = try std.fs.path.join(set.arena, &.{ set.components_dir_path, path });

    try set.compile(marked, label, core_domain);
}

/// Every design-system component, reached by a view or not: an installed plugin's view may
/// have the host draw any of them, so the binary carries them all, drafts (`.next`) aside.
/// In stem order.
fn compile_all_components(set: *Set) !void {
    std.debug.assert(!set.plugin);

    var stems: std.ArrayList([]const u8) = .empty;
    var iterator = set.components.iterator();

    while (iterator.next()) |entry| {
        try stems.append(set.arena, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, stems.items, {}, less_than);

    for (stems.items) |stem| {
        const path = set.components.get(stem).?;

        // A `.next` file is the design system's draft of a family, never its published part.
        const draft = std.mem.indexOf(u8, path, ".next.") != null;

        if (draft or set.has(stem) or compiled_file(set, path)) {
            continue;
        }

        try compile_component(set, stem, path);
    }
}

/// Whether the design system's file at `path` is compiled already, under any stem.
fn compiled_file(set: *const Set, path: []const u8) bool {
    std.debug.assert(path.len > 0);

    for (set.modules.items) |module| {
        if (std.mem.endsWith(u8, module.filename, path)) {
            return true;
        }
    }

    return false;
}

/// Audit aid: the root element of a design-system component gets `data-ds="<Stem>"`, so
/// the admin stylesheet can outline what the design system draws. A root that is another
/// component or a fragment is left alone; the component it wraps carries the mark. A
/// `Dynamic` root forwards its attributes, so it is marked like an intrinsic.
fn mark_design_system(arena: std.mem.Allocator, source: []const u8, stem: []const u8) ![]const u8 {
    std.debug.assert(stem.len > 0);
    std.debug.assert(source.len <= file_bytes_max);

    const function_at = std.mem.indexOf(u8, source, "export function ") orelse return source;
    const return_at = std.mem.indexOfPos(u8, source, function_at, "return (") orelse return source;
    var tag_at = return_at + "return (".len;

    while (tag_at < source.len and std.ascii.isWhitespace(source[tag_at])) {
        tag_at += 1;
    }

    if (tag_at + 1 >= source.len or source[tag_at] != '<') {
        return source;
    }

    const dynamic_root = std.mem.startsWith(u8, source[tag_at..], "<Dynamic");

    if (!std.ascii.isLower(source[tag_at + 1]) and !dynamic_root) {
        return source;
    }

    var name_end = tag_at + 1;

    while (name_end < source.len) : (name_end += 1) {
        const byte = source[name_end];

        if (!std.ascii.isAlphanumeric(byte) and byte != '-') {
            break;
        }
    }

    std.debug.assert(name_end > tag_at + 1);

    return std.fmt.allocPrint(arena, "{s} data-ds=\"{s}\"{s}", .{
        source[0..name_end],
        stem,
        source[name_end..],
    });
}

fn imports_values(import: anytype) bool {
    std.debug.assert(import.source.len > 0);
    std.debug.assert(import.names.len <= 256);

    for (import.names) |name| {
        if (!name.type_only) {
            return true;
        }
    }

    return false;
}

/// One `<symbol>` per icon the compiled set names, as a component the shell renders once.
fn compile_sprite(set: *Set, ui_dirs: []const []const u8, icons_dir_path: []const u8) !void {
    std.debug.assert(icons_dir_path.len > 0);
    std.debug.assert(set.modules.items.len > 0);

    var icons_dir = try std.Io.Dir.cwd().openDir(set.io, icons_dir_path, .{});
    defer icons_dir.close(set.io);

    var names: std.ArrayList([]const u8) = .empty;
    try names.append(set.arena, icon_always);

    for (set.sources.items) |source| {
        try collect_icon_names(set.arena, source, &names);
    }

    for (ui_dirs) |ui_dir_path| {
        try collect_runtime_icons(set, ui_dir_path, &names);
    }

    std.mem.sort([]const u8, names.items, {}, less_than);

    var out: std.Io.Writer.Allocating = .init(set.arena);
    try out.writer.writeAll("export function IconSprite() {\n  return (\n" ++
        "    <svg id=\"publr-icon-sprite\" " ++
        // Hidden by size, never `display:none`: an icon's clip paths and masks would not
        // render from a sprite that is not displayed.
        "style=\"position:absolute;width:0;height:0;overflow:hidden\" aria-hidden=\"true\">\n");

    for (names.items) |name| {
        try write_symbol(set, icons_dir, name, &out.writer);
    }

    try out.writer.writeAll("    </svg>\n  );\n}\n");
    try set.compile(out.written(), sprite_stem ++ ".ptsx", core_domain);
}

/// `<ui_dir>/icons.txt`: the icons a page names at runtime (`name={row.icon}`), which the
/// source scan cannot see. One name per line; absent when nothing needs it.
fn collect_runtime_icons(
    set: *Set,
    ui_dir_path: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    std.debug.assert(ui_dir_path.len > 0);
    std.debug.assert(names.items.len >= 1);

    const path = try std.fs.path.join(set.arena, &.{ ui_dir_path, "icons.txt" });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(set.io, path, set.arena, limit) catch |err| {
        return if (err == error.FileNotFound) {} else err;
    };
    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \r\t");

        if (name.len == 0 or contains(names.items, name)) {
            continue;
        }

        if (names.items.len == icons_max) {
            return error.TooManyIcons;
        }

        try names.append(set.arena, try set.arena.dupe(u8, name));
    }
}

/// Every `name="..."` on an `<Icon` element in `source`, deduplicated into `names`.
fn collect_icon_names(
    arena: std.mem.Allocator,
    source: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    std.debug.assert(names.items.len <= icons_max);
    std.debug.assert(names.items.len >= 1);

    var at: usize = 0;

    while (std.mem.indexOfPos(u8, source, at, "<Icon")) |tag_at| {
        const tag_end = std.mem.indexOfScalarPos(u8, source, tag_at, '>') orelse break;
        const tag = source[tag_at..tag_end];
        at = tag_end;
        const name_at = std.mem.indexOf(u8, tag, "name=\"") orelse continue;
        const value = tag[name_at + "name=\"".len ..];
        const value_end = std.mem.indexOfScalar(u8, value, '"') orelse continue;
        const name = value[0..value_end];

        if (contains(names.items, name)) {
            continue;
        }

        if (names.items.len == icons_max) {
            return error.TooManyIcons;
        }

        try names.append(arena, try arena.dupe(u8, name));
    }
}

fn contains(names: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);
    std.debug.assert(names.len <= icons_max);

    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) {
            return true;
        }
    }

    return false;
}

/// The icon's artwork without its `<svg>` wrapper, one line, under the sprite's id scheme.
fn write_symbol(set: *Set, icons_dir: std.Io.Dir, name: []const u8, out: *std.Io.Writer) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, name, '/') == null);

    const file = try std.fmt.allocPrint(set.arena, "{s}.svg", .{name});
    const svg = icons_dir.readFileAlloc(set.io, file, set.arena, .limited(file_bytes_max)) catch {
        std.debug.print("pjsx_gen: a view names the icon \"{s}\", which does not exist\n", .{name});

        return error.UnknownIcon;
    };
    const open_end = std.mem.indexOfScalar(u8, svg, '>') orelse return error.MalformedSvg;
    const close = std.mem.lastIndexOf(u8, svg, "</svg>") orelse return error.MalformedSvg;
    const body = std.mem.trim(u8, svg[open_end + 1 .. close], " \t\r\n");

    try out.print(
        "      <symbol id=\"publr-icon-{s}\" viewBox=\"0 0 24 24\" fill=\"none\">",
        .{name},
    );
    var lines = std.mem.tokenizeAny(u8, body, "\r\n");

    while (lines.next()) |line| {
        try out.writeAll(std.mem.trim(u8, line, " \t"));
    }

    try out.writeAll("</symbol>\n");
}

/// The whole set through the `zig` target, one file per module plus the three
/// program-wide files.
fn lower(set: *Set, out_dir: std.Io.Dir) !void {
    std.debug.assert(set.modules.items.len > 0);
    std.debug.assert(set.modules.items.len <= modules_max);

    const arena = set.arena;

    try layouts.check(set.modules.items);

    var program = pjsx.targets.zig.Program.init(arena, set.modules.items) catch |err| {
        return report(err, "program");
    };

    program.request = pjsx.targets.zig.requestFields(request.Shape(ShapeNode));
    // Root paths in URL attributes go under the path the project is served at.
    program.url_base = "admin.base";
    // A site's interactive views write their classes with the site's book.
    program.classes_field = "publr_classes";
    program.templates_field = "publr_templates";

    if (set.engine) {
        program.expressions_field = "publr_expressions";
    }

    if (set.plugin) {
        const callable = try callable_names(set);

        const own = set.own.items;

        installed.write_plugin(arena, set.io, &program, own, callable, out_dir) catch |err| {
            return report(err, "plugin");
        };

        // The plugin's own stores, served at `<admin>/plugin/<name>/stores.js` beside the
        // admin's, which the page loads first: the runtime two folders up.
        var own_browser: std.Io.Writer.Allocating = .init(arena);

        try browser_imports(set, &own_browser.writer, own, "../../");
        try shared_helpers(set, &own_browser.writer, own);
        program.stores_of = own;
        program.runtime_path = "../../publr.js";
        try own_browser.writer.writeAll(program.storesFile(arena) catch |err| {
            return report(err, "stores.js");
        });
        try out_dir.writeFile(set.io, .{
            .sub_path = "stores.js",
            .data = own_browser.written(),
        });
        return;
    }

    if (set.script) {
        return lower_script(set, program, out_dir);
    }

    for (set.modules.items) |module| {
        const name = module.component.name;
        const code = program.lower(arena, name) catch |err| return report(err, name);
        const file_name = try std.fmt.allocPrint(arena, "{s}.zig", .{name});
        try out_dir.writeFile(set.io, .{
            .sub_path = file_name,
            .data = code,
        });
    }

    const views = program.viewsFile(arena) catch |err| return report(err, "views.zig");
    const classes = program.classesFile(arena) catch |err| return report(err, "classes.txt");
    var browser: std.Io.Writer.Allocating = .init(arena);
    // The class book first: every class the stores write is written by its short name.
    try browser.writer.writeAll("import \"./class-book.js\";\n");
    try browser_imports(set, &browser.writer, null, "./");
    try shared_helpers(set, &browser.writer, null);
    try browser.writer.writeAll(try program.storesFile(arena));
    const stores = browser.written();
    try out_dir.writeFile(set.io, .{
        .sub_path = "views.zig",
        .data = try std.mem.concat(arena, u8, &.{
            views,
            "\n/// What an installed plugin's view may have the host draw.\n",
            "pub const callable = @import(\"callable.zig\");\n",
        }),
    });
    try out_dir.writeFile(set.io, .{
        .sub_path = "callable.zig",
        .data = try callable_file(set),
    });
    try installed.write_stand_ins(arena, set.io, try callable_names(set), out_dir);
    try out_dir.writeFile(set.io, .{
        .sub_path = "classes.txt",
        .data = classes,
    });
    try out_dir.writeFile(set.io, .{
        .sub_path = "stores.js",
        .data = stores,
    });
    try out_dir.writeFile(set.io, .{
        .sub_path = "expressions.js",
        .data = program.serverFile(arena) catch |err| return report(err, "expressions.js"),
    });
}

/// `--script`: the render as JavaScript, the browser's stores, the classes and the
/// components a page may place, for a host with no compiler.
fn lower_script(set: *Set, program: pjsx.targets.zig.Program, out_dir: std.Io.Dir) !void {
    std.debug.assert(set.script);
    std.debug.assert(set.placeable > 0);

    const arena = set.arena;
    const render = pjsx.targets.render_js.programFile(arena, program) catch |err| {
        return report(err, "render.js");
    };
    var browser: std.Io.Writer.Allocating = .init(arena);

    try browser.writer.writeAll("import \"./class-book.js\";\n");
    try browser_imports(set, &browser.writer, null, "./");
    try shared_helpers(set, &browser.writer, null);
    try browser.writer.writeAll(try program.storesFile(arena));
    try script.write(set.io, out_dir, .{
        .arena = arena,
        .render = render,
        .browser = browser.written(),
        .classes = program.classesFile(arena) catch |err| return report(err, "classes.txt"),
        .placeable = set.modules.items[0..set.placeable],
    });
}

/// Every design-system component compiled, and the admin's layouts and components, in
/// stem order: what an installed plugin's view may have the host draw.
fn callable_names(set: *Set) ![]const []const u8 {
    std.debug.assert(set.modules.items.len > 0);

    var names: std.ArrayList([]const u8) = .empty;

    for (set.modules.items) |module| {
        const stem = stem_of(module.filename);
        var admin = false;

        for (set.admin_parts.items) |part| {
            admin = admin or std.mem.eql(u8, part, stem);
        }

        if (set.components.contains(stem) or admin) {
            try names.append(set.arena, module.component.name);
        }
    }

    std.mem.sort([]const u8, names.items, {}, less_than);

    std.debug.assert(names.items.len <= modules_max);

    return names.items;
}

/// `callable.zig`: `callable_names` as the host's dispatcher reads them.
fn callable_file(set: *Set) ![]const u8 {
    const names = try callable_names(set);
    var out: std.Io.Writer.Allocating = .init(set.arena);

    std.debug.assert(names.len > 0);

    try out.writer.writeAll("//! Generated by pjsx_gen: what an installed plugin's view " ++
        "may have the host draw.\npub const names = [_][]const u8{\n");

    for (names) |name| {
        try out.writer.print("    \"{s}\",\n", .{name});
    }

    try out.writer.writeAll("};\n");

    return out.written();
}

/// The helpers stores import from other modules: each module's in a scope of its own, so
/// its private names never meet another's (`const stack` in two of them), answering the
/// names the stores import, under the names they import them as.
fn shared_helpers(set: *Set, out: *std.Io.Writer, kept: ?[]const []const u8) !void {
    std.debug.assert(set.modules.items.len > 0);

    var named: std.ArrayList(Named) = .empty;

    for (set.modules.items) |module| {
        if (module.component.store_registration == null) {
            continue;
        }

        if (!is_kept(kept, module.component.name)) {
            continue;
        }

        for (module.component.imports) |import| {
            if (is_runtime(import.source)) {
                continue;
            }

            const stem = stem_of(import.source);
            const shared = shared_of(set, stem) orelse continue;

            try refuse_store_bound(set, module, stem, import.names);

            const code = module.component.store_registration.?.code;

            // Only what the store runs: a helper passed on as an action is a name, not code.
            for (import.names) |name| {
                const helper = !name.type_only and helper_in(shared, name.imported) and
                    names_word(code, name.local);

                if (!helper) {
                    continue;
                }

                const seen = for (named.items) |known| {
                    if (std.mem.eql(u8, known.local, name.local)) {
                        const same = std.mem.eql(u8, known.stem, stem) and
                            std.mem.eql(u8, known.imported, name.imported);

                        if (same) {
                            break true;
                        }

                        std.debug.print("pjsx_gen: two stores import {s} from different " ++
                            "modules\n", .{name.local});
                        return error.Failed;
                    }
                } else false;

                if (!seen) {
                    try named.append(set.arena, .{
                        .stem = stem,
                        .imported = name.imported,
                        .local = name.local,
                    });
                }
            }
        }
    }

    try write_scopes(set, named.items, out);
}

/// A helper a store imports: from which module, by its name there and its name here.
const Named = struct {
    stem: []const u8,
    imported: []const u8,
    local: []const u8,
};

/// Each module's helpers in a scope of their own, the imported ones let out.
fn write_scopes(set: *Set, named: []const Named, out: *std.Io.Writer) !void {
    std.debug.assert(set.modules.items.len > 0);

    var stems: std.ArrayList([]const u8) = .empty;

    for (named) |first| {
        if (contains(stems.items, first.stem)) {
            continue;
        }

        try stems.append(set.arena, first.stem);
        try out.print("\n// {s}\nconst {{", .{first.stem});

        for (named) |one| {
            if (std.mem.eql(u8, one.stem, first.stem)) {
                try out.print(" {s}: {s},", .{ one.imported, one.local });
            }
        }

        try out.writeAll(" } = (() => {\n");

        for (shared_of(set, first.stem).?.component.declarations) |declaration| {
            if (declaration.shared()) {
                try out.print("{s}\n", .{declaration.code});
            }
        }

        try out.writeAll("return {");

        for (named) |one| {
            if (std.mem.eql(u8, one.stem, first.stem)) {
                try out.print(" {s},", .{one.imported});
            }
        }

        try out.writeAll(" };\n})();\n");
    }
}

/// Whether `module` shares a helper named `name`: one bound to no store.
fn helper_in(module: *const Module, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (module.component.declarations) |declaration| {
        if (std.mem.eql(u8, declaration.name, name)) {
            return declaration.shared();
        }
    }

    return false;
}

/// A helper that reads its module's state runs only in that module's store: an island
/// whose store calls one fails the build rather than the page.
fn refuse_store_bound(set: *const Set, importer: anytype, stem: []const u8, names: anytype) !void {
    std.debug.assert(stem.len > 0);

    const code = importer.component.store_registration.?.code;

    for (set.modules.items) |module| {
        if (!std.mem.eql(u8, stem_of(std.fs.path.basename(module.filename)), stem)) {
            continue;
        }

        for (names) |name| {
            for (module.component.declarations) |declaration| {
                if (!name.type_only and declaration.store_bound and
                    std.mem.eql(u8, declaration.name, name.imported) and
                    names_word(code, name.local))
                {
                    std.debug.print(
                        "pjsx_gen: {s}: {s} reads {s}'s state, so only {s} may run it\n",
                        .{ importer.filename, name.imported, stem, stem },
                    );
                    return error.Failed;
                }
            }
        }
    }
}

/// Whether `code` has `word` as a name of its own, not part of a longer one.
fn names_word(code: []const u8, word: []const u8) bool {
    std.debug.assert(word.len > 0);

    var at: usize = 0;

    while (std.mem.indexOfPos(u8, code, at, word)) |found| {
        const end = found + word.len;
        const before = found > 0 and is_name_char(code[found - 1]);
        const after = end < code.len and is_name_char(code[end]);

        if (!before and !after) {
            return true;
        }

        at = end;
    }

    return false;
}

fn is_name_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

fn shared_of(set: *const Set, stem: []const u8) ?*const Module {
    std.debug.assert(stem.len > 0);

    for (set.modules.items) |module| {
        if (std.mem.eql(u8, stem_of(std.fs.path.basename(module.filename)), stem)) {
            return module;
        }
    }

    return null;
}

/// Whether `name` is among `kept`; every name is when `kept` is null.
fn is_kept(kept: ?[]const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    const list = kept orelse return true;

    for (list) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

fn is_runtime(source: []const u8) bool {
    return std.mem.eql(u8, source, runtime_import) or
        std.mem.eql(u8, source, "publr") or std.mem.startsWith(u8, source, "publr/");
}

/// The runtime's modules the stores of `kept` (every module when null) import, from
/// `prefix` (`./`, or `../../` for an installed plugin's stores).
fn browser_imports(
    set: *Set,
    writer: *std.Io.Writer,
    kept: ?[]const []const u8,
    prefix: []const u8,
) !void {
    std.debug.assert(set.modules.items.len > 0);
    std.debug.assert(set.modules.items.len <= modules_max);

    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;

    // A plugin's views: their `ctx` in the browser (`Publr.ctx`) is made by the operations
    // runtime, which must have run before any of their stores starts.
    if (kept != null) {
        try writer.print("import \"{s}publr-operations.js\";\n", .{prefix});
    }

    for (set.modules.items) |module| {
        if (!is_kept(kept, module.component.name)) {
            continue;
        }

        for (module.component.imports) |entry| {
            if (!is_runtime(entry.source)) {
                continue;
            }

            const source = if (std.mem.eql(u8, entry.source, "publr"))
                try std.fmt.allocPrint(set.arena, "{s}publr.js", .{prefix})
            else if (std.mem.startsWith(u8, entry.source, "publr/"))
                try std.fmt.allocPrint(set.arena, "{s}publr-{s}.js", .{ prefix, entry.source[6..] })
            else
                continue;

            for (entry.names) |name| {
                if (name.type_only or std.mem.eql(u8, name.local, "Publr")) {
                    continue;
                }

                const signature = try std.fmt.allocPrint(set.arena, "{s}:{s}", .{
                    source, name.imported,
                });
                const found = try seen.getOrPut(set.arena, name.local);

                if (found.found_existing) {
                    if (!std.mem.eql(u8, found.value_ptr.*, signature)) {
                        return error.ConflictingBrowserImport;
                    }

                    continue;
                }

                found.value_ptr.* = signature;
                try writer.print("import {{ {s} as {s} }} from \"{s}\";\n", .{
                    name.imported, name.local, source,
                });
            }
        }
    }
}

fn usage() u8 {
    std.debug.print("usage: pjsx_gen [--engine] [--plugin | --all-components] <ui_dir> " ++
        "<components_dir> <icons_dir> <out_dir> [<plugin_ui_dir> ...]\n", .{});

    return 2;
}

/// The compiler's diagnostic is the message; anything else is named as-is.
fn report(err: anyerror, name: []const u8) error{Failed} {
    std.debug.assert(name.len > 0);
    std.debug.assert(@errorName(err).len > 0);

    if (err == error.Pjsx) {
        std.debug.print("pjsx_gen: {s}: {s}\n", .{ name, pjsx.lastError() });
    } else {
        std.debug.print("pjsx_gen: {s}: {s}\n", .{ name, @errorName(err) });
    }

    return error.Failed;
}

/// `Button/Button.ptsx` for the stem `Button`.
fn is_canonical(path: []const u8, stem: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(stem.len > 0);

    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return false;
    const family = path[0..slash];
    const file = path[slash + 1 ..];

    return std.mem.eql(u8, family, stem) and
        std.mem.eql(u8, file[0..@min(file.len, stem.len)], stem) and
        std.mem.eql(u8, file[stem.len..], ".ptsx");
}

fn less_than(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// `@publr/ui/Dropdown.ptsx` → `Dropdown`; `Button/Button.ptsx` → `Button`.
fn stem_of(source: []const u8) []const u8 {
    std.debug.assert(source.len > 0);

    const slash = std.mem.lastIndexOfScalar(u8, source, '/');
    const start = if (slash) |index| index + 1 else 0;
    const dot = std.mem.indexOfScalarPos(u8, source, start, '.') orelse source.len;

    std.debug.assert(dot >= start);

    return source[start..dot];
}

test "the exported component name is read off the source" {
    const source = "x\nexport function SidebarRail({ props }: Props) {}";
    try std.testing.expectEqualStrings("SidebarRail", exported_component(source).?);
    try std.testing.expect(exported_component("const value = 1;") == null);
}

test "stems drop the path and the extension" {
    try std.testing.expectEqualStrings("Button", stem_of("@publr/ui/Button.ptsx"));
    try std.testing.expectEqualStrings("Button", stem_of("Button/Button.ptsx"));
    try std.testing.expectEqualStrings("Layout", stem_of("./Layout.ptsx"));
}

test "icon names are collected from Icon elements only, once each" {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(std.testing.allocator);
    try names.append(std.testing.allocator, icon_always);
    const source = "<Icon name=\"grid\" size=\"sm\" /> <Icon name=\"grid\"/> " ++
        "<Input name=\"q\" /> <Icon\n name=\"file\">";
    try collect_icon_names(std.testing.allocator, source, &names);
    try std.testing.expectEqual(@as(usize, 3), names.items.len);
    try std.testing.expectEqualStrings("grid", names.items[1]);
    try std.testing.expectEqualStrings("file", names.items[2]);

    for (names.items[1..]) |name| {
        std.testing.allocator.free(name);
    }
}
