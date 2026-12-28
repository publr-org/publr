//! The fonts in an app's `public/`, kept by browsers for a year. A public file has one address
//! whatever it holds, so it is kept a minute and asked for again; a font the pages name is
//! written there under an address that carries its content's hash
//! (`/_app/public/<hash>/fonts/inter.woff2`), which changes with the font. The plain address
//! goes on answering as ever.
//!
//! Only fonts, and only where every use of one is in the pages: a font that a stylesheet or a
//! script in `public/` names too keeps its plain address, or a page would load it twice.

const std = @import("std");
const state = @import("state.zig");
const Context = @import("context.zig").Context;

const App = state.App;

/// Inside the app; then the hash, a slash and the file's path in `public/`.
pub const prefix = "/_app/public/";
pub const hash_len: u32 = 16;
const file_bytes_max: u32 = 32 << 20;
/// An app with more fonts than this keeps the rest at their plain addresses.
const fonts_max: u32 = 256;
const entries_max: u32 = 65_536;
const extensions = [_][]const u8{ ".woff2", ".woff", ".ttf", ".otf" };
const naming_extensions = [_][]const u8{ ".css", ".js", ".mjs" };

pub const Font = struct {
    /// Inside `public/`: `fonts/inter.woff2`.
    path: []const u8,
    hash: [hash_len]u8,
};

pub fn hash_of(bytes: []const u8) [hash_len]u8 {
    var out: [hash_len]u8 = undefined;
    const written = std.fmt.bufPrint(&out, "{x:0>16}", .{std.hash.Fnv1a_64.hash(bytes)}) catch
        unreachable;

    std.debug.assert(written.len == hash_len);

    return out;
}

fn has_extension(path: []const u8, wanted: []const []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(wanted.len > 0);

    for (wanted) |extension| {
        if (std.mem.endsWith(u8, path, extension)) {
            return true;
        }
    }

    return false;
}

/// The fonts of the folder at `public_dir` with their hashes, by path; none when it is not
/// there. One that cannot be read is left out: its plain address answers for it.
pub fn read(
    gpa: std.mem.Allocator,
    io: std.Io,
    public_dir: []const u8,
) error{OutOfMemory}![]const Font {
    std.debug.assert(public_dir.len > 0);

    // The browser build has its files one at a time, and no browser cache to spare.
    if (@import("builtin").target.cpu.arch == .wasm32) {
        return &.{};
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const found = read_into(arena_state.allocator(), io, public_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return &.{},
        else => {
            std.log.warn("fonts of {s} keep their plain addresses: {t}", .{ public_dir, err });
            return &.{};
        },
    };
    const kept = try gpa.alloc(Font, found.len);
    var done: u32 = 0;
    errdefer {
        for (kept[0..done]) |font| {
            gpa.free(font.path);
        }

        gpa.free(kept);
    }

    for (found, kept) |font, *out| {
        out.* = .{
            .path = try gpa.dupe(u8, font.path),
            .hash = font.hash,
        };
        done += 1;
    }

    return kept;
}

pub fn free(gpa: std.mem.Allocator, fonts: []const Font) void {
    std.debug.assert(fonts.len <= fonts_max);

    for (fonts) |font| {
        gpa.free(font.path);
    }

    gpa.free(fonts);
}

fn read_into(arena: std.mem.Allocator, io: std.Io, public_dir: []const u8) ![]const Font {
    std.debug.assert(public_dir.len > 0);

    var dir = try std.Io.Dir.cwd().openDir(io, public_dir, .{
        .iterate = true,
    });
    defer dir.close(io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var fonts: std.ArrayList(Font) = .empty;
    var naming: std.ArrayList([]const u8) = .empty;
    var visited: u32 = 0;

    while (try walker.next(io)) |entry| {
        visited += 1;

        if (visited > entries_max) {
            break;
        }

        if (entry.kind != .file or is_hidden(entry.path)) {
            continue;
        }

        const limit: std.Io.Limit = .limited(file_bytes_max);

        if (has_extension(entry.path, &extensions) and fonts.items.len < fonts_max) {
            const bytes = try dir.readFileAlloc(io, entry.path, arena, limit);

            try fonts.append(arena, .{
                .path = try arena.dupe(u8, entry.path),
                .hash = hash_of(bytes),
            });
        } else if (has_extension(entry.path, &naming_extensions) and
            !std.mem.eql(u8, entry.path, "style.css"))
        {
            // `style.css` is compiled into the pages; any other goes out as it is.
            try naming.append(arena, try dir.readFileAlloc(io, entry.path, arena, limit));
        }
    }

    return named_by_pages(arena, fonts.items, naming.items);
}

/// The fonts no public stylesheet or script names, in path order: the same folder gives the
/// same list, which the app's build stamp follows.
fn named_by_pages(
    arena: std.mem.Allocator,
    fonts: []const Font,
    naming: []const []const u8,
) ![]const Font {
    std.debug.assert(fonts.len <= fonts_max);

    var kept: std.ArrayList(Font) = .empty;

    for (fonts) |font| {
        const name = std.fs.path.basename(font.path);
        const named = for (naming) |text| {
            if (std.mem.indexOf(u8, text, name) != null) {
                break true;
            }
        } else false;

        if (!named) {
            try kept.append(arena, font);
        }
    }

    std.mem.sort(Font, kept.items, {}, by_path);

    return kept.items;
}

fn by_path(_: void, left: Font, right: Font) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

fn is_hidden(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    return path[0] == '.' or std.mem.indexOf(u8, path, "/.") != null;
}

/// What an address under `prefix` names; null for one that names no font so.
pub fn asked(inside: []const u8) ?Font {
    std.debug.assert(std.mem.startsWith(u8, inside, prefix));

    const rest = inside[prefix.len..];

    if (rest.len <= hash_len + 1 or rest[hash_len] != '/') {
        return null;
    }

    const path = rest[hash_len + 1 ..];

    if (path[0] == '/' or is_hidden(path) or !has_extension(path, &extensions)) {
        return null;
    }

    return .{
        .path = path,
        .hash = rest[0..hash_len].*,
    };
}

/// `html` with the address of every font of the app that carries its hash, wherever a tag or a
/// `<style>` names it by its plain one, in any language of the site.
pub fn apply(arena: std.mem.Allocator, context: Context, html: []const u8) ![]const u8 {
    const app = context.app;

    std.debug.assert(app.spec.name.len > 0);

    // A preview's pages have addresses of their own.
    if (app.fonts.len == 0 or context.preview_base != null) {
        return html;
    }

    const localized = try std.mem.concat(arena, u8, &.{
        app.link_root(),
        context.place.address,
        app.mount_path(),
    });

    return rewrite(arena, app.fonts, .{ app.public_base, localized }, html);
}

/// `bases` are what a plain address may start with; the first starts what is written.
fn rewrite(
    arena: std.mem.Allocator,
    fonts: []const Font,
    bases: [2][]const u8,
    html: []const u8,
) ![]const u8 {
    std.debug.assert(fonts.len > 0);
    std.debug.assert(fonts.len <= fonts_max);

    var out: std.ArrayList(u8) = .empty;
    var written: u32 = 0;
    var at: u32 = 0;

    std.debug.assert(html.len <= std.math.maxInt(u32));

    while (std.mem.indexOfAnyPos(u8, html, at, "\"'(")) |open| {
        at = @intCast(open + 1);

        if (at >= html.len or html[at] != '/') {
            continue;
        }

        const end = std.mem.indexOfAnyPos(u8, html, at, "\"')<> \n") orelse break;
        const font = font_at(fonts, bases, html[at..end]) orelse continue;

        if (!closes(html[open], html[end]) or !in_markup(html[0..open])) {
            continue;
        }

        try out.appendSlice(arena, html[written..at]);
        try out.appendSlice(arena, bases[0]);
        try out.appendSlice(arena, prefix);
        try out.appendSlice(arena, &font.hash);
        try out.append(arena, '/');
        try out.appendSlice(arena, font.path);
        written = @intCast(end);
        at = written;
    }

    if (written == 0) {
        return html;
    }

    try out.appendSlice(arena, html[written..]);

    return out.items;
}

fn closes(open: u8, close: u8) bool {
    return if (open == '(') close == ')' else close == open;
}

fn font_at(fonts: []const Font, bases: [2][]const u8, address: []const u8) ?Font {
    std.debug.assert(fonts.len > 0);

    if (address.len == 0 or !has_extension(address, &extensions)) {
        return null;
    }

    for (bases) |base| {
        const rest = std.mem.cutPrefix(u8, address, base) orelse continue;
        const path = std.mem.cutPrefix(u8, rest, "/") orelse continue;

        for (fonts) |font| {
            if (std.mem.eql(u8, font.path, path)) {
                return font;
            }
        }
    }

    return null;
}

/// Whether what follows `before` is in a tag or a `<style>`: an address in the page's text
/// stays as written.
fn in_markup(before: []const u8) bool {
    std.debug.assert(before.len <= std.math.maxInt(u32));

    const opened = std.mem.lastIndexOfScalar(u8, before, '<') orelse return false;
    const closed = std.mem.lastIndexOfScalar(u8, before, '>') orelse 0;

    return opened >= closed or std.mem.startsWith(u8, before[opened..], "<style");
}

const test_fonts = [_]Font{.{
    .path = "fonts/serif.woff2",
    .hash = "0123456789abcdef".*,
}};

test "a font's address carries its hash in tags and styles, and stays as written in text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const kept = "/_app/public/0123456789abcdef/fonts/serif.woff2";
    const page = try rewrite(arena, &test_fonts, .{
        "",
        "/en",
    }, "<link href=\"/fonts/serif.woff2\">" ++
        "<link href='/en/fonts/serif.woff2'><style>@font-face{src:url(/fonts/serif.woff2)}" ++
        "</style><p>url(/fonts/serif.woff2)</p><a href=\"/fonts/serif.woff2?v=1\">" ++
        "<a href=\"https://a.example/fonts/serif.woff2\"><a href=\"/fonts/sans.woff2\">");

    try std.testing.expectEqualStrings("<link href=\"" ++ kept ++ "\"><link href='" ++ kept ++
        "'><style>@font-face{src:url(" ++ kept ++ ")}</style><p>url(/fonts/serif.woff2)</p>" ++
        "<a href=\"/fonts/serif.woff2?v=1\"><a href=\"https://a.example/fonts/serif.woff2\">" ++
        "<a href=\"/fonts/sans.woff2\">", page);

    const mounted = try rewrite(arena, &test_fonts, .{
        "/docs",
        "/en/docs",
    }, "<a href=\"/fonts/serif.woff2\">" ++
        "<a href=\"/docs/fonts/serif.woff2\">");

    try std.testing.expectEqualStrings("<a href=\"/fonts/serif.woff2\"><a href=\"/docs" ++ kept ++
        "\">", mounted);
}

test "an address under the prefix names a hash and a font, never a hidden path or another file" {
    const font = asked(prefix ++ "0123456789abcdef/fonts/serif.woff2").?;

    try std.testing.expectEqualStrings("fonts/serif.woff2", font.path);
    try std.testing.expectEqualStrings("0123456789abcdef", &font.hash);
    try std.testing.expect(asked(prefix) == null);
    try std.testing.expect(asked(prefix ++ "0123456789abcdef/") == null);
    try std.testing.expect(asked(prefix ++ "0123456789abcdef/../a.woff2") == null);
    try std.testing.expect(asked(prefix ++ "0123456789abcdef/a/../../b.woff2") == null);
    try std.testing.expect(asked(prefix ++ "0123456789abcdef/style.css") == null);
    try std.testing.expect(asked(prefix ++ "short/fonts/serif.woff2") == null);
}

test "the fonts read are those no public stylesheet or script names, hashed by content" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    const root = try scratch.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    for ([_][2][]const u8{
        .{ "serif.woff2", "one" },
        .{ "icons.woff", "two" },
        .{ "widget.css", "@font-face{src:url(icons.woff)}" },
        .{ "style.css", "@font-face{src:url(/serif.woff2)}" },
    }) |file| {
        try scratch.dir.writeFile(io, .{
            .sub_path = file[0],
            .data = file[1],
        });
    }

    const fonts = try read(gpa, io, root);
    defer free(gpa, fonts);

    try std.testing.expectEqual(@as(usize, 1), fonts.len);
    try std.testing.expectEqualStrings("serif.woff2", fonts[0].path);
    try std.testing.expectEqualStrings(&hash_of("one"), &fonts[0].hash);

    const none = try read(gpa, io, "no/such/folder");

    try std.testing.expectEqual(@as(usize, 0), none.len);
}
