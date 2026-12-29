const std = @import("std");
const spec_module = @import("spec.zig");
const kept_fonts = @import("kept_fonts.zig");

const Spec = spec_module.Spec;
const File = spec_module.File;

pub const version_len: u32 = 16;
pub const assets_max = spec_module.assets_max;

/// An embedded asset under the fingerprint, owned by the app.
pub const Asset = struct {
    path: []const u8,
    data: []const u8,
};

/// The generated code and the CSS as one token: `?v=` on every generated URL.
pub fn stamp(spec: *const Spec, css: []const u8) [version_len]u8 {
    std.debug.assert(spec.assets.len <= assets_max);
    std.debug.assert(spec.assets.len > 0);

    var hash = std.hash.Fnv1a_64.init();
    var out: [version_len]u8 = undefined;

    for (spec.assets) |file| {
        hash.update(file.path);
        hash.update(file.data);
    }

    hash.update(css);
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{hash.final()}) catch unreachable;

    return out;
}

/// Every template's path and text, the fingerprint, the app's address, the fonts whose hashes
/// its pages hold and core's own source
/// (`engine_stamp`: a Publr that renders differently builds every page again), as one stamp.
pub fn build_stamp(
    spec: *const Spec,
    version: *const [version_len]u8,
    url: []const u8,
    fonts: []const kept_fonts.Font,
) [version_len]u8 {
    std.debug.assert(url.len > 0);
    std.debug.assert(spec.name.len > 0);

    var hash = std.hash.Fnv1a_64.init();
    var out: [version_len]u8 = undefined;

    for (spec.templates) |file| {
        hash.update(file.path);
        hash.update(file.data);
    }

    for (spec.fonts) |font| {
        hash.update(font.family);
        hash.update(font.url);

        for (font.faces) |face| {
            hash.update(face.src);
            hash.update(std.mem.asBytes(&face.weight_min));
            hash.update(std.mem.asBytes(&face.weight_max));
            hash.update(if (face.italic) "i" else "n");
        }
    }

    hash.update(version);
    hash.update(url);

    for (fonts) |font| {
        hash.update(font.path);
        hash.update(&font.hash);
    }

    hash.update(spec_module.engine_stamp);
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{hash.final()}) catch unreachable;

    return out;
}

/// The embedded assets under the fingerprint: every `"./x.js"` import in a JS file becomes
/// `"./x.js?v=<token>"`, so a module reached through another is as immutable as the one
/// the page linked. Everything else is embedded as it is. Each file is read once, whatever
/// the number of its siblings: an app of many modules loads in time with their size.
pub fn rewrite(
    gpa: std.mem.Allocator,
    files: []const File,
    version: *const [version_len]u8,
) ![]const Asset {
    std.debug.assert(files.len <= assets_max);
    std.debug.assert(version.len == version_len);

    var modules: std.StringHashMapUnmanaged(void) = .empty;
    defer modules.deinit(gpa);

    for (files) |file| {
        if (std.mem.endsWith(u8, file.path, ".js")) {
            try modules.put(gpa, file.path, {});
        }
    }

    const rewritten = try gpa.alloc(Asset, files.len);
    var done: u32 = 0;
    errdefer {
        for (rewritten[0..done]) |file| {
            gpa.free(file.data);
        }

        gpa.free(rewritten);
    }

    for (files, rewritten) |embedded, *out| {
        out.* = .{
            .path = embedded.path,
            .data = try fingerprint_imports(gpa, &modules, embedded, version),
        };
        done += 1;
    }

    return rewritten;
}

/// `embedded` with `?v=<version>` after each quoted `./<module>` naming one of `modules`, in
/// one pass over the text: at every `"./` and `'./`, the sibling it names up to the closing
/// quote, if it names one.
fn fingerprint_imports(
    gpa: std.mem.Allocator,
    modules: *const std.StringHashMapUnmanaged(void),
    embedded: File,
    version: *const [version_len]u8,
) ![]const u8 {
    std.debug.assert(embedded.path.len > 0);
    std.debug.assert(version.len == version_len);

    if (!std.mem.endsWith(u8, embedded.path, ".js")) {
        return gpa.dupe(u8, embedded.data);
    }

    const data = embedded.data;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var copied: usize = 0;
    var at: usize = 0;
    var last: []const u8 = "";
    // A quote with none after it closes no later name either: never looked for again.
    var unclosed: [2]bool = .{ false, false };

    // Bounded by the data: every pass moves past at least one byte.
    while (std.mem.indexOfPos(u8, data, at, "./")) |found| {
        at = found + 2;

        const quote = if (found > 0) data[found - 1] else 0;

        if (quote != '"' and quote != '\'') {
            continue;
        }

        const side: u1 = @intFromBool(quote == '\'');

        if (unclosed[side]) {
            continue;
        }

        const close = std.mem.indexOfScalarPos(u8, data, at, quote) orelse {
            unclosed[side] = true;
            continue;
        };
        const named = data[at..close];

        // The quote that ended this name before does not open it again.
        if (!modules.contains(named) or (found - 1 == copied and std.mem.eql(u8, named, last))) {
            continue;
        }

        try out.appendSlice(gpa, data[copied..close]);
        try out.appendSlice(gpa, "?v=");
        try out.appendSlice(gpa, version);
        copied = close;
        at = close;
        last = named;
    }

    try out.appendSlice(gpa, data[copied..]);

    return out.toOwnedSlice(gpa);
}

pub fn free(gpa: std.mem.Allocator, assets: []const Asset) void {
    std.debug.assert(assets.len <= assets_max);

    for (assets) |file| {
        gpa.free(file.data);
    }

    gpa.free(assets);
}

/// The JS files `root` imports, transitively, breadth first, each once, by path.
pub fn imports_of(
    gpa: std.mem.Allocator,
    assets: []const Asset,
    root: []const u8,
) ![]const []const u8 {
    std.debug.assert(root.len > 0);
    std.debug.assert(assets.len <= assets_max);

    var reached: [assets_max][]const u8 = undefined;
    var count: u32 = 0;
    var next: u32 = 0;

    reached[0] = root;
    count += 1;

    while (next < count) : (next += 1) {
        const data = find(assets, reached[next]) orelse continue;

        for (assets) |candidate| {
            const already = contains(reached[0..count], candidate.path);
            const imported = std.mem.indexOf(u8, data, candidate.path) != null;

            if (std.mem.endsWith(u8, candidate.path, ".js") and imported and !already) {
                reached[count] = candidate.path;
                count += 1;
            }
        }
    }

    return gpa.dupe([]const u8, reached[1..count]);
}

pub fn find(assets: []const Asset, path: []const u8) ?[]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(assets.len <= assets_max);

    for (assets) |file| {
        if (std.mem.eql(u8, file.path, path)) {
            return file.data;
        }
    }

    return null;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);
    std.debug.assert(list.len <= assets_max);

    for (list) |item| {
        if (std.mem.eql(u8, item, wanted)) {
            return true;
        }
    }

    return false;
}

const test_files = [_]File{
    .{
        .path = "a.js",
        .data = "import './b.js';",
    },
    .{
        .path = "b.js",
        .data = "export const bee = 1;",
    },
    .{
        .path = "c.css",
        .data = "import './b.js';",
    },
};

const test_spec: Spec = .{
    .name = "test",
    .label = "test",
    .folder = "test",
    .mount = .{
        .path = "/",
    },
    .roles = &.{},
    .plugins = null,
    .templates = &.{.{
        .path = "content/index.publr",
        .data = "<p>hi</p>",
    }},
    .assets = &test_files,
    .tokens = .{
        .tokens = &.{},
    },
    .style_css = "",
    .interactive_classes = "",
    .pjsx_components = &.{},
    .pjsx_renders = &.{},
    .middleware = null,
};

test "the build stamp follows the fingerprint, the address and the fonts" {
    const one = stamp(&test_spec, "a{}");
    const two = stamp(&test_spec, "b{}");

    try std.testing.expect(!std.mem.eql(u8, &one, &two));
    try std.testing.expectEqualStrings(&one, &stamp(&test_spec, "a{}"));

    const same = build_stamp(&test_spec, &one, "http://a", &.{});
    const again = build_stamp(&test_spec, &one, "http://a", &.{});
    const styled = build_stamp(&test_spec, &two, "http://a", &.{});
    const moved = build_stamp(&test_spec, &one, "http://b", &.{});
    const lettered = build_stamp(&test_spec, &one, "http://a", &.{.{
        .path = "serif.woff2",
        .hash = kept_fonts.hash_of("one"),
    }});

    try std.testing.expectEqualStrings(&same, &again);
    try std.testing.expect(!std.mem.eql(u8, &same, &styled));
    try std.testing.expect(!std.mem.eql(u8, &same, &moved));
    try std.testing.expect(!std.mem.eql(u8, &same, &lettered));
}

test "relative imports between scripts carry the fingerprint; other files are untouched" {
    const version: [version_len]u8 = "0123456789abcdef".*;
    const rewritten = try rewrite(std.testing.allocator, &test_files, &version);
    defer free(std.testing.allocator, rewritten);

    try std.testing.expectEqualStrings("import './b.js?v=0123456789abcdef';", rewritten[0].data);
    try std.testing.expectEqualStrings("import './b.js';", rewritten[2].data);

    const imports = try imports_of(std.testing.allocator, rewritten, "a.js");
    defer std.testing.allocator.free(imports);

    try std.testing.expectEqual(@as(usize, 1), imports.len);
    try std.testing.expectEqualStrings("b.js", imports[0]);
}

test "every way a script names its siblings is rewritten, and nothing beside it" {
    const version: [version_len]u8 = "0123456789abcdef".*;
    const cases = [_]struct {
        path: []const u8,
        data: []const u8,
        expected: []const u8,
    }{
        // Several imports, both quotes, one of them twice; it is imported back below.
        .{
            .path = "href.js",
            .data = "import { a } from \"./ref.js\";\nimport './base.js';\n" ++
                "const again = () => import(\"./ref.js\");\n",
            .expected = "import { a } from \"./ref.js?v=0123456789abcdef\";\n" ++
                "import './base.js?v=0123456789abcdef';\n" ++
                "const again = () => import(\"./ref.js?v=0123456789abcdef\");\n",
        },
        // Names that end or start as another's; a file importing itself.
        .{
            .path = "ref.js",
            .data = "import './href.js';import './ref.js';import \"./database.js\";" ++
                "import './nested/ref.js';import './ref.json';",
            .expected = "import './href.js?v=0123456789abcdef';" ++
                "import './ref.js?v=0123456789abcdef';" ++
                "import \"./database.js?v=0123456789abcdef\";" ++
                "import './nested/ref.js?v=0123456789abcdef';import './ref.json';",
        },
        // A quoted name counts wherever it stands; anything else in a text or comment does not.
        .{
            .path = "base.js",
            .data = "const text = './ref.js'; // see ./ref.js, \"ref.js\" and \"../ref.js\"\n" ++
                "`./ref.js`; './ref.js\"; \"./ref.js'; './gone.js'; \"./ and './ref.js'",
            .expected = "const text = './ref.js?v=0123456789abcdef'; " ++
                "// see ./ref.js, \"ref.js\" and \"../ref.js\"\n" ++
                "`./ref.js`; './ref.js\"; \"./ref.js'; './gone.js'; " ++
                "\"./ and './ref.js?v=0123456789abcdef'",
        },
        // Two names that share a quote, and a text that ends inside a name.
        .{
            .path = "database.js",
            .data = "'./ref.js'./base.js'./base.js' './ref.js",
            .expected = "'./ref.js?v=0123456789abcdef'" ++
                "./base.js?v=0123456789abcdef'./base.js' './ref.js",
        },
        .{
            .path = "nested/ref.js",
            .data = "export const none = 1;",
            .expected = "export const none = 1;",
        },
        .{
            .path = "empty.js",
            .data = "",
            .expected = "",
        },
        // Only scripts are rewritten, and only scripts are named with it.
        .{
            .path = "ref.json",
            .data = "{\"from\":\"./ref.js\"}",
            .expected = "{\"from\":\"./ref.js\"}",
        },
    };

    var files: [cases.len]File = undefined;

    for (cases, &files) |case, *file| {
        file.* = .{
            .path = case.path,
            .data = case.data,
        };
    }

    const rewritten = try rewrite(std.testing.allocator, &files, &version);
    defer free(std.testing.allocator, rewritten);

    for (cases, rewritten) |case, file| {
        try std.testing.expectEqualStrings(case.path, file.path);
        try std.testing.expectEqualStrings(case.expected, file.data);
    }
}

fn check_allocation_failure(gpa: std.mem.Allocator) !void {
    const version: [version_len]u8 = "0123456789abcdef".*;
    const rewritten = try rewrite(gpa, &test_files, &version);
    defer free(gpa, rewritten);
}

test "rewriting frees the full allocation after every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        check_allocation_failure,
        .{},
    );
}

test "every quoted import of a sibling module is stamped once, in one pass over the file" {
    const version: [version_len]u8 = "0123456789abcdef".*;
    const files = [_]File{
        .{
            .path = "main.js",
            .data = "import \"./a.js\";import './lib/b.js';x(\"./a.js?v=1\");y('./gone.js');" ++
                "z(\"./a.js\") + ./a.js + \"./a.js",
        },
        .{
            .path = "a.js",
            .data = "",
        },
        .{
            .path = "lib/b.js",
            .data = "export {};",
        },
    };
    const rewritten = try rewrite(std.testing.allocator, &files, &version);
    defer free(std.testing.allocator, rewritten);

    try std.testing.expectEqualStrings("import \"./a.js?v=0123456789abcdef\";" ++
        "import './lib/b.js?v=0123456789abcdef';x(\"./a.js?v=1\");y('./gone.js');" ++
        "z(\"./a.js?v=0123456789abcdef\") + ./a.js + \"./a.js", rewritten[0].data);
    try std.testing.expectEqualStrings("export {};", rewritten[2].data);
}
