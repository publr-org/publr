//! The classes an app's own `style.css` defines under a name a utility has too: `.h-xl`, a
//! heading size, also gets the utility's `height: 36rem`, beneath the author's rule. Said by
//! `apps load` only where a template uses the class and the utility adds what the rule does
//! not set, so a rule that sets it all says nothing.
const std = @import("std");
const jit = @import("publr_jit");
const engine = @import("../../template.zig");
const spec_module = @import("spec.zig");

const Spec = spec_module.Spec;

/// Adds a warning for each such class, once.
pub fn warn(
    arena: std.mem.Allocator,
    spec: *const Spec,
    program: ?*const engine.Program,
    out: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    std.debug.assert(spec.name.len > 0);

    if (spec.style_css.len == 0) {
        return;
    }

    const own_css = try without_comments(arena, spec.style_css);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var tokens = std.mem.tokenizeAny(u8, spec.interactive_classes, " \t\r\n");

    while (tokens.next()) |class| {
        try used.put(arena, class, {});
    }

    for (if (program) |loaded| loaded.classes else &.{}) |class| {
        try used.put(arena, class, {});
    }

    var defined: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    var blocks: Blocks = .{
        .css = own_css,
    };

    while (blocks.next()) |block| {
        var selectors = std.mem.splitScalar(u8, block.selector, ',');

        while (selectors.next()) |selector| {
            const class = class_defined(selector) orelse continue;

            if (!used.contains(class)) {
                continue;
            }

            const set = try defined.getOrPut(arena, class);

            if (!set.found_existing) {
                set.value_ptr.* = .empty;
            }

            var declarations: Declarations = .{
                .rest = block.body,
            };

            while (declarations.next()) |declaration| {
                try set.value_ptr.append(arena, declaration.property);
            }
        }
    }

    for (defined.keys(), defined.values()) |class, set| {
        const added = try added_by_utility(arena, spec, class, set.items);

        if (added.len > 0) {
            try out.append(arena, try std.fmt.allocPrint(arena, "[{s}] public/style.css: " ++
                ".{s} is also the utility {s}, which adds {s} beneath your rule. Give " ++
                "your class another name, or set it in your rule when you want it", .{
                spec.name,
                class,
                class,
                added,
            }));
        }
    }
}

/// What the utility named `class` declares that `set` does not, as CSS: `height: 36rem`;
/// empty when there is no such utility, or the rule sets all of it.
fn added_by_utility(
    arena: std.mem.Allocator,
    spec: *const Spec,
    class: []const u8,
    set: []const []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(class.len > 0);

    const compiled = jit.compile(arena, spec.tokens, &.{class}, .{
        .minify = true,
    });
    const css = compiled catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Dropped error: a theme no class compiles with, which fails the app's own
        // stylesheet; this only words a warning.
        error.UnsupportedFeature => return "",
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    var blocks: Blocks = .{
        .css = css,
    };

    while (blocks.next()) |block| {
        var declarations: Declarations = .{
            .rest = block.body,
        };

        while (declarations.next()) |declaration| {
            const variable = std.mem.startsWith(u8, declaration.property, "--");

            if (variable or sets(set, declaration.property)) {
                continue;
            }

            if (out.written().len > 0) {
                out.writer.writeAll("; ") catch return error.OutOfMemory;
            }

            out.writer.print("{s}: {s}", .{
                declaration.property,
                value_of(spec, declaration.value),
            }) catch return error.OutOfMemory;
        }
    }

    return out.written();
}

/// A value the theme names (`var(--container-xl)`) as what it stands for (`36rem`).
fn value_of(spec: *const Spec, value: []const u8) []const u8 {
    std.debug.assert(spec.name.len > 0);

    const opening = "var(--";

    if (!std.mem.startsWith(u8, value, opening) or value[value.len - 1] != ')') {
        return value;
    }

    return jit.lookup(spec.tokens, value[opening.len .. value.len - 1]) orelse value;
}

fn sets(properties: []const []const u8, property: []const u8) bool {
    std.debug.assert(property.len > 0);

    for (properties) |own| {
        if (std.ascii.eqlIgnoreCase(own, property) or jit.book.shorthand_covers(own, property)) {
            return true;
        }
    }

    return false;
}

/// The class a selector defines: `.card`, alone. `.menu .flex` and `.card.hidden` only add
/// to a class where it stands, by someone who knows its name.
fn class_defined(selector: []const u8) ?[]const u8 {
    std.debug.assert(selector.len <= spec_bytes_max);

    const trimmed = std.mem.trim(u8, selector, " \t\r\n");

    if (trimmed.len < 2 or trimmed[0] != '.') {
        return null;
    }

    for (trimmed[1..]) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_') {
            return null;
        }
    }

    return trimmed[1..];
}

const spec_bytes_max: u32 = 64 << 20;

const Block = struct {
    selector: []const u8,
    body: []const u8,
};

/// The rules of a stylesheet, those inside `@media` and `@layer` too; one that holds other
/// rules is read as those.
const Blocks = struct {
    css: []const u8,
    at: u32 = 0,

    fn next(blocks: *Blocks) ?Block {
        std.debug.assert(blocks.at <= blocks.css.len);

        const css = blocks.css;

        while (std.mem.indexOfScalarPos(u8, css, blocks.at, '{')) |open| {
            const start = if (std.mem.lastIndexOfAny(u8, css[blocks.at..open], "};")) |before|
                blocks.at + before + 1
            else
                blocks.at;
            const end = std.mem.indexOfAnyPos(u8, css, open + 1, "{}") orelse css.len;

            blocks.at = @intCast(open + 1);

            if (end < css.len and css[end] == '}') {
                blocks.at = @intCast(end + 1);

                return .{
                    .selector = css[start..open],
                    .body = css[open + 1 .. end],
                };
            }
        }

        return null;
    }
};

const Declaration = struct {
    property: []const u8,
    value: []const u8,
};

const Declarations = struct {
    rest: []const u8,

    fn next(declarations: *Declarations) ?Declaration {
        std.debug.assert(declarations.rest.len <= spec_bytes_max);

        while (declarations.rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, declarations.rest, ';') orelse
                declarations.rest.len;
            const text = declarations.rest[0..end];

            declarations.rest = declarations.rest[@min(end + 1, declarations.rest.len)..];

            const colon = std.mem.indexOfScalar(u8, text, ':') orelse continue;
            const property = std.mem.trim(u8, text[0..colon], " \t\r\n");

            if (property.len > 0) {
                return .{
                    .property = property,
                    .value = std.mem.trim(u8, text[colon + 1 ..], " \t\r\n"),
                };
            }
        }

        return null;
    }
};

fn without_comments(arena: std.mem.Allocator, css: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(css.len <= spec_bytes_max);

    var out: std.ArrayList(u8) = .empty;
    var rest = css;

    while (std.mem.indexOf(u8, rest, "/*")) |start| {
        try out.appendSlice(arena, rest[0..start]);

        const end = std.mem.indexOfPos(u8, rest, start + 2, "*/") orelse return out.items;

        rest = rest[end + 2 ..];
    }

    try out.appendSlice(arena, rest);

    return out.items;
}

const testing = std.testing;

fn warnings_for(
    arena: std.mem.Allocator,
    style_css: []const u8,
    classes: []const u8,
) ![]const []const u8 {
    std.debug.assert(style_css.len > 0);

    const spec: Spec = .{
        .name = "www",
        .label = "www",
        .folder = "www",
        .mount = .{
            .path = "/",
        },
        .roles = &.{},
        .plugins = null,
        .templates = &.{},
        .assets = &.{},
        .tokens = jit.default_theme,
        .style_css = style_css,
        .interactive_classes = classes,
        .pjsx_components = &.{},
        .pjsx_renders = &.{},
        .middleware = null,
    };
    var out: std.ArrayList([]const u8) = .empty;

    try warn(arena, &spec, null, &out);

    return out.items;
}

test "a class of the app's own that is also a utility is warned of, with what it adds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const css = "/* .p-4 { } */ .h2 { margin: 0 }\n@media (min-width: 40em) { .h-xl, .big { " ++
        "font-size: 4rem; } }\n.h-xl { font-size: 3rem }";
    const said = try warnings_for(arena, css, "h-xl big h2 p-4");

    try testing.expectEqual(@as(usize, 1), said.len);
    try testing.expect(std.mem.indexOf(u8, said[0], "[www] public/style.css: .h-xl is") != null);
    try testing.expect(std.mem.indexOf(u8, said[0], "height: 36rem") != null);
}

test "no warning where nothing surprising happens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quiet = [_][2][]const u8{
        // No template uses it.
        .{ ".h-xl { font-size: 3rem }", "card" },
        // The rule sets what the utility does, by its own name or a wider one.
        .{ ".hidden { display: none } .pt-4 { padding: 2rem }", "hidden pt-4" },
        // A utility adjusted where it stands, not a class of the app's own.
        .{ ".menu .flex { gap: 4px } .card.hidden { opacity: 0 }", "menu flex card hidden" },
        // No utility of that name.
        .{ ".card { padding: 1rem } .hero-title { margin: 0 }", "card hero-title" },
    };

    for (quiet) |case| {
        const said = try warnings_for(arena, case[0], case[1]);

        testing.expectEqual(@as(usize, 0), said.len) catch |err| {
            std.debug.print("{s}\n", .{said[0]});
            return err;
        };
    }
}
