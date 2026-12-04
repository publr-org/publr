//! An app's stylesheet and its class book, made when the app loads: every declaration of
//! the classes its templates and interactive components name gets a short name, and the
//! sheet styles them by those names. Pages write their classes through the book; the
//! browser gets it as `class-book.js`, imported before the stores.
const std = @import("std");
const jit = @import("publr_jit");
const engine = @import("../../template.zig");
const spec_module = @import("spec.zig");

const Spec = spec_module.Spec;

const preflight_css = @embedFile("apps_preflight_css");

/// The module the browser installs the book from, beside `stores.js`.
pub const script_path = "class-book.js";

pub const Sheet = struct {
    /// Preflight, the app's own `style.css`, then the utilities; owned by the `gpa` given.
    css: []const u8,
    /// Owned by the arena given.
    book: jit.Book,
};

/// The sheet and the book for `spec`'s templates (`program`) and interactive components.
/// A class the app's own `style.css` selects is the author's: pages write it as it is, and
/// the utility of that name, if there is one, is styled under it too, beneath `style.css`.
pub fn compile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    spec: *const Spec,
    program: ?*const engine.Program,
) !Sheet {
    std.debug.assert(preflight_css.len > 0);
    std.debug.assert(spec.name.len > 0);

    var own: std.ArrayList([]const u8) = .empty;
    var reserved: std.ArrayList([]const u8) = .empty;

    // The app's own CSS and the preflight select classes by their names: no short name
    // may be one of them.
    try jit.book.selectedClasses(arena, spec.style_css, &own);
    try reserved.appendSlice(arena, own.items);
    try jit.book.selectedClasses(arena, preflight_css, &reserved);

    const named = try namedClasses(arena, spec, program, own.items);
    const book = try jit.book.build(gpa, arena, spec.tokens, .{
        .classes = named.booked,
        .reserved = reserved.items,
    });
    const utilities = try jit.compileBook(arena, spec.tokens, &book, .{
        .minify = spec_module.minify,
    });
    const kept_utilities = if (named.kept.len > 0)
        try jit.compile(arena, spec.tokens, named.kept, .{
            .minify = spec_module.minify,
        })
    else
        "";
    const separator: []const u8 = if (spec_module.minify) "" else "\n";
    const parts = [_][]const u8{
        preflight_css, separator, spec.style_css, separator, utilities, separator, kept_utilities,
    };

    std.debug.assert(book.classes.len <= named.booked.len);

    return .{
        .css = try std.mem.concat(gpa, u8, &parts),
        .book = book,
    };
}

const Named = struct {
    /// The classes the book names, repeats included.
    booked: []const []const u8,
    /// The classes named that the app's own CSS selects, once each.
    kept: []const []const u8,
};

/// Every class the templates and interactive components name, split by whether the app's
/// own CSS (`own`) selects it.
fn namedClasses(
    arena: std.mem.Allocator,
    spec: *const Spec,
    program: ?*const engine.Program,
    own: []const []const u8,
) !Named {
    var owned: std.StringHashMapUnmanaged(bool) = .empty;
    var booked: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    var all: std.ArrayList([]const u8) = .empty;

    for (own) |class| {
        try owned.put(arena, class, false);
    }

    if (program) |loaded| {
        try all.appendSlice(arena, loaded.classes);
    }

    var tokens = std.mem.tokenizeAny(u8, spec.interactive_classes, " \t\r\n");

    while (tokens.next()) |class| {
        try all.append(arena, class);
    }

    for (all.items) |class| {
        const seen = owned.getPtr(class) orelse {
            try booked.append(arena, class);
            continue;
        };

        if (!seen.*) {
            seen.* = true;
            try kept.append(arena, class);
        }
    }

    std.debug.assert(booked.items.len + kept.items.len <= all.items.len);
    std.debug.assert(kept.items.len <= own.len);

    return .{
        .booked = booked.items,
        .kept = kept.items,
    };
}

/// `class-book.js`: the book installed in PublrJS's merge, owned by `arena`.
pub fn script(arena: std.mem.Allocator, book: *const jit.Book) ![]const u8 {
    std.debug.assert(book.atom_starts.len == book.classes.len + 1);

    var out: std.Io.Writer.Allocating = .init(arena);

    try jit.book.writeScript(book, &out.writer, "./publr-class-merge.js");

    std.debug.assert(out.written().len > 0);

    return out.written();
}

test "a class the app's own CSS styles keeps its name, and its utility still applies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec: Spec = .{
        .name = "bakery",
        .label = "bakery",
        .folder = "bakery",
        .mount = .{
            .path = "/",
        },
        .roles = &.{},
        .plugins = null,
        .templates = &.{},
        .assets = &.{},
        .tokens = jit.default_theme,
        .style_css = ".grid { grid-template-columns: repeat(3, 1fr); }\n.card { padding: 1rem; }",
        .interactive_classes = "grid p-4 card grid",
        .pjsx_components = &.{},
        .pjsx_renders = &.{},
        .middleware = null,
    };
    const compiled = try compile(std.testing.allocator, arena, &spec, null);
    defer std.testing.allocator.free(compiled.css);

    try std.testing.expect(compiled.book.class_id("grid") == null);
    try std.testing.expect(compiled.book.class_id("card") == null);
    try std.testing.expect(compiled.book.class_id("p-4") != null);

    var page: std.Io.Writer.Allocating = .init(arena);

    try compiled.book.write_class(&page.writer, "grid");
    try std.testing.expectEqualStrings("grid", page.written());
    try std.testing.expect(std.mem.indexOf(u8, compiled.css, "repeat(3, 1fr)") != null);

    const kept_rule = std.mem.indexOf(u8, compiled.css, ".grid") orelse unreachable;
    const utility_rule = std.mem.lastIndexOf(u8, compiled.css, ".grid") orelse unreachable;

    try std.testing.expect(kept_rule < utility_rule);
    try std.testing.expect(std.mem.indexOf(u8, compiled.css[utility_rule..], "display") != null);
}
