const std = @import("std");
const app = @import("../app.zig");
const srcset = @import("srcset.zig");

const Mount = app.Mount;
const base_path = app.base_path;
const valid_mount = app.valid_mount;

pub const host_len_max: u32 = 255;

/// The request's app, and the path inside it (`/` and on).
pub const Resolved = struct {
    index: u32,
    path: []const u8,
};

/// The app a request is for: a subdomain of `domain` goes to the app mounted there;
/// anything else to the path mount with the longest prefix. Null when nothing answers.
pub fn resolve(
    mounts: []const Mount,
    domain: []const u8,
    host: []const u8,
    path: []const u8,
) ?Resolved {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');

    if (subdomain_of(host, domain)) |label| {
        for (mounts, 0..) |mount, index| {
            if (mount == .subdomain and std.ascii.eqlIgnoreCase(mount.subdomain, label)) {
                return .{
                    .index = @intCast(index),
                    .path = path,
                };
            }
        }
    }

    var best: ?Resolved = null;
    var best_len: u32 = 0;

    for (mounts, 0..) |mount, index| {
        if (mount != .path) {
            continue;
        }

        const inside = within(mount.path, path) orelse continue;
        const length: u32 = @intCast(mount.path.len);

        if (best == null or length > best_len) {
            best = .{
                .index = @intCast(index),
                .path = inside,
            };
            best_len = length;
        }
    }

    if (best) |found| {
        std.debug.assert(found.path.len > 0);
        std.debug.assert(found.path[0] == '/');
    }

    return best;
}

/// `path` as seen from under `prefix`, or null when it is not under it.
fn within(prefix: []const u8, path: []const u8) ?[]const u8 {
    std.debug.assert(prefix.len > 0);
    std.debug.assert(path[0] == '/');

    if (prefix.len == 1) {
        return path;
    }

    if (!std.mem.startsWith(u8, path, prefix)) {
        return null;
    }

    if (path.len == prefix.len) {
        return "/";
    }

    if (path[prefix.len] != '/') {
        return null;
    }

    return path[prefix.len..];
}

/// The first label of `host` when the rest is `domain` (ports ignored, any case).
fn subdomain_of(host: []const u8, domain: []const u8) ?[]const u8 {
    std.debug.assert(host.len <= 64 << 10);

    if (domain.len == 0 or host.len > host_len_max) {
        return null;
    }

    const bare = without_port(host);

    if (bare.len <= domain.len + 1) {
        return null;
    }

    const cut = bare.len - domain.len;

    if (bare[cut - 1] != '.' or !std.ascii.eqlIgnoreCase(bare[cut..], without_port(domain))) {
        return null;
    }

    const label = bare[0 .. cut - 1];

    if (std.mem.indexOfScalar(u8, label, '.') != null) {
        return null;
    }

    return label;
}

fn without_port(host: []const u8) []const u8 {
    std.debug.assert(host.len <= host_len_max);

    const colon = std.mem.lastIndexOfScalar(u8, host, ':') orelse return host;

    if (std.mem.indexOfScalar(u8, host[colon..], ']') != null) {
        return host;
    }

    return host[0..colon];
}

/// Where an app answers, from the project's address: under it for a path mount, before its
/// host for a subdomain (`https://example.com` and `app` are `https://app.example.com`).
/// Null when `base_url` is not `scheme://host...` or the result would not fit `buffer`.
pub fn url(buffer: []u8, base_url: []const u8, mount: Mount) ?[]const u8 {
    std.debug.assert(buffer.len > 0);
    std.debug.assert(valid_mount(mount));

    const scheme_end = std.mem.indexOf(u8, base_url, "://") orelse return null;
    const host_at = scheme_end + 3;

    if (host_at >= base_url.len) {
        return null;
    }

    const written = switch (mount) {
        .path => std.fmt.bufPrint(buffer, "{s}{s}", .{ base_url, base_path(mount) }),
        .subdomain => |label| std.fmt.bufPrint(buffer, "{s}{s}.{s}", .{
            base_url[0..host_at],
            label,
            base_url[host_at..],
        }),
    };

    return written catch null;
}

/// The host of the project's address, without its port: what subdomains hang from.
pub fn domain_of(base_url: []const u8) []const u8 {
    std.debug.assert(base_url.len <= 64 << 10);

    const scheme_end = std.mem.indexOf(u8, base_url, "://") orelse return "";
    const rest = base_url[scheme_end + 3 ..];
    const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];

    if (host.len > host_len_max) {
        return "";
    }

    return without_port(host);
}

/// The host of an address with its port, as a request names it in `Host`:
/// `admin.localhost:8080` of `http://admin.localhost:8080/admin`; empty when it is not
/// `scheme://host...`.
pub fn host_of(address: []const u8) []const u8 {
    std.debug.assert(address.len <= 64 << 10);

    const scheme_end = std.mem.indexOf(u8, address, "://") orelse return "";
    const rest = address[scheme_end + 3 ..];
    const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];

    return if (host.len > host_len_max) "" else host;
}

/// The scheme and host of an address, its path left off: `http://localhost:8080`.
pub fn origin_of(address: []const u8) []const u8 {
    const host = host_of(address);

    if (host.len == 0) {
        return "";
    }

    const scheme_end = std.mem.indexOf(u8, address, "://").?;

    std.debug.assert(scheme_end + 3 + host.len <= address.len);

    return address[0 .. scheme_end + 3 + host.len];
}

test "an address's host keeps its port; its origin drops the path" {
    const admin = "http://admin.localhost:8080/a";

    try std.testing.expectEqualStrings("admin.localhost:8080", host_of(admin));
    try std.testing.expectEqualStrings("example.com", host_of("https://example.com"));
    try std.testing.expectEqualStrings("", host_of("example.com"));
    try std.testing.expectEqualStrings("http://admin.localhost:8080", origin_of(admin));
    try std.testing.expectEqualStrings("", origin_of("/admin"));
}

/// The path of the project's public address, which it is served under: `/environments/dev` of
/// `https://ada.publr.app/environments/dev`; empty at the root.
pub fn path_of(address: []const u8) []const u8 {
    const scheme = std.mem.indexOf(u8, address, "://") orelse return "";
    const rest = address[scheme + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return "";
    const path = std.mem.trimEnd(u8, rest[slash..], "/");

    std.debug.assert(path.len == 0 or path[0] == '/');

    return path;
}

test "the base is the path of the public address" {
    const dev = "/environments/dev";

    try std.testing.expectEqualStrings(dev, path_of("https://ada.publr.app/environments/dev"));
    try std.testing.expectEqualStrings(dev, path_of("https://ada.publr.app/environments/dev/"));
    try std.testing.expectEqualStrings("", path_of("https://ada.publr.app"));
    try std.testing.expectEqualStrings("", path_of("https://ada.publr.app/"));
    try std.testing.expectEqualStrings("", path_of("http://127.0.0.1:8080"));
}

/// Attributes whose value is an address the browser follows or loads.
pub fn url_attribute(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    const names = [_][]const u8{ "href", "src", "action", "formaction", "poster" };

    for (names) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) {
            return true;
        }
    }

    return false;
}

/// Whether following `value` would run it as a script (`javascript:`, `vbscript:`): what a
/// URL attribute never carries from an expression, since its value is often content. Read
/// as a browser reads it: leading spaces and control characters skipped, tabs and line
/// breaks inside the scheme ignored, any case.
pub fn runs_script(value: []const u8) bool {
    std.debug.assert(value.len <= 1 << 30);

    const schemes = [_][]const u8{ "javascript:", "vbscript:" };

    for (schemes) |scheme| {
        var matched: u32 = 0;

        for (value) |char| {
            if (char == '\t' or char == '\n' or char == '\r') {
                continue;
            }

            if (matched == 0 and char <= ' ') {
                continue;
            }

            if (std.ascii.toLower(char) != scheme[matched]) {
                break;
            }

            matched += 1;

            if (matched == scheme.len) {
                return true;
            }
        }
    }

    return false;
}

/// What a URL attribute carries in place of an address that would run as a script.
pub const inert = "#";

test "runs_script: the schemes a browser would run, however they are spelled" {
    try std.testing.expect(runs_script("javascript:alert(1)"));
    try std.testing.expect(runs_script(" \x01JaVa\tScr\nipt:alert(1)"));
    try std.testing.expect(runs_script("vbscript:x"));
    try std.testing.expect(!runs_script("/javascript:alert(1)"));
    try std.testing.expect(!runs_script("https://example.com/?next=javascript:1"));
    try std.testing.expect(!runs_script("javascript"));
    try std.testing.expect(!runs_script(""));
}

/// Whether a root path lacks the base the project is served under: never another host
/// (`//…`), a full address, a fragment, or a path already at or under it. The same rule as
/// the admin's renders (`rt.needs_base`) and the browser's (`Publr.url`).
pub fn needs_base(base: []const u8, value: []const u8) bool {
    std.debug.assert(base.len == 0 or base[0] == '/');

    if (base.len == 0 or value.len == 0 or value[0] != '/') {
        return false;
    }

    if (value.len > 1 and value[1] == '/') {
        return false;
    }

    if (!std.mem.startsWith(u8, value, base)) {
        return true;
    }

    const rest = value[base.len..];

    return !(rest.len == 0 or rest[0] == '/' or rest[0] == '?' or rest[0] == '#');
}

test "a root path is written under the base, once" {
    const base = "/environments/dev";

    try std.testing.expect(needs_base(base, "/admin"));
    try std.testing.expect(needs_base(base, "/environments/devx"));
    try std.testing.expect(!needs_base(base, "/environments/dev/admin"));
    try std.testing.expect(!needs_base(base, "/environments/dev?x=1"));
    try std.testing.expect(!needs_base(base, "//cdn.example/a.js"));
    try std.testing.expect(!needs_base(base, "https://example.com/"));
    try std.testing.expect(!needs_base(base, "#top"));
    try std.testing.expect(!needs_base("", "/admin"));
    try std.testing.expect(url_attribute("HREF") and !url_attribute("data-href"));
}

/// What a root path in a URL attribute is written under: a media library address
/// (`/media/…`) under `media`, where the site's media is served: never under a language's
/// address, which `base` may end with (`/en`). Any other root path under `base` when it
/// lacks it; empty for anything else.
pub fn prefix_of(base: []const u8, media: []const u8, value: []const u8) []const u8 {
    std.debug.assert(base.len == 0 or base[0] == '/');
    std.debug.assert(media.len == 0 or media[media.len - 1] != '/');

    if (std.mem.startsWith(u8, value, media_prefix)) {
        return media;
    }

    return if (needs_base(base, value)) base else "";
}

const media_prefix = "/media/";

/// Markup that arrives as text (a record's rich text, a design override, already sanitized)
/// with each root path in an address attribute under `base`, as a template's own are: the
/// block editor writes `/media/…` and `/about`, which a project served under a path needs
/// carried; a media address goes under `media` (`prefix_of`).
/// Attributes are read as the sanitizer writes them, `name="value"`.
pub fn markup_under(
    arena: std.mem.Allocator,
    base: []const u8,
    media: []const u8,
    markup: []const u8,
) ![]const u8 {
    std.debug.assert(base.len == 0 or base[0] == '/');

    if ((base.len == 0 and media.len == 0) or std.mem.indexOf(u8, markup, "=\"/") == null) {
        return markup;
    }

    var out: std.ArrayList(u8) = .empty;
    var rest = markup;

    while (std.mem.indexOf(u8, rest, "=\"")) |equals| {
        const value_start = equals + 2;
        const value_end = std.mem.indexOfScalarPos(u8, rest, value_start, '"') orelse break;
        const name_start = if (std.mem.lastIndexOfAny(u8, rest[0..equals], " \t\r\n")) |space|
            space + 1
        else
            0;
        const name = rest[name_start..equals];
        const value = rest[value_start..value_end];

        try out.appendSlice(arena, rest[0..value_start]);

        if (name.len > 0 and srcset.attribute(name)) {
            var each = srcset.candidates_of(value);

            while (each.next()) |candidate| {
                try out.appendSlice(arena, candidate.before);
                try out.appendSlice(arena, prefix_of(base, media, candidate.url));
                try out.appendSlice(arena, candidate.url);
                try out.appendSlice(arena, candidate.after);
            }
        } else {
            if (name.len > 0 and url_attribute(name)) {
                try out.appendSlice(arena, prefix_of(base, media, value));
            }

            try out.appendSlice(arena, value);
        }
        rest = rest[value_end..];
    }

    try out.appendSlice(arena, rest);

    std.debug.assert(out.items.len >= markup.len);

    return out.items;
}

test "markup from a record carries the base on its root paths, once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "/demo/site";
    const markup = "<a href=\"/about\" class=\"x\"><img src=\"/media/a.jpg\" alt=\"/x\"></a>" ++
        "<a href=\"/demo/site/work\">w</a><a href=\"https://e.com/\">e</a>";
    const under = try markup_under(arena, base, base, markup);

    try std.testing.expectEqualStrings("<a href=\"/demo/site/about\" class=\"x\">" ++
        "<img src=\"/demo/site/media/a.jpg\" alt=\"/x\"></a>" ++
        "<a href=\"/demo/site/work\">w</a><a href=\"https://e.com/\">e</a>", under);
    try std.testing.expectEqualStrings(markup, try markup_under(arena, "", "", markup));

    const cdn = "https://cdn.test";

    try std.testing.expectEqualStrings("<a href=\"/demo/site/about\" class=\"x\">" ++
        "<img src=\"https://cdn.test/media/a.jpg\" alt=\"/x\"></a>" ++
        "<a href=\"/demo/site/work\">w</a><a href=\"https://e.com/\">e</a>", try markup_under(
        arena,
        base,
        cdn,
        markup,
    ));
    try std.testing.expectEqualStrings(cdn, prefix_of("", cdn, "/media/a.jpg?w=40"));
    try std.testing.expectEqualStrings("", prefix_of("", cdn, "/mediaeval"));
    try std.testing.expectEqualStrings("", prefix_of("/en", "", "/media/a.jpg"));
    try std.testing.expectEqualStrings("/en", prefix_of("/en", "", "/mediaeval"));
    try std.testing.expectEqualStrings("", prefix_of("", "", "/media/a.jpg"));
}

/// A path the browser shows, without the base the project is served under:
/// `/environments/dev/about` is `/about`. Anything outside the base as it is.
pub fn without_base(base: []const u8, path: []const u8) []const u8 {
    std.debug.assert(base.len == 0 or base[0] == '/');

    if (base.len == 0 or !std.mem.startsWith(u8, path, base)) {
        return path;
    }

    const rest = path[base.len..];

    if (rest.len == 0) {
        return "/";
    }

    return if (rest[0] == '/') rest else path;
}

test "a path the browser shows loses the base, and only the base" {
    const base = "/environments/dev";

    try std.testing.expectEqualStrings("/about", without_base(base, "/environments/dev/about"));
    try std.testing.expectEqualStrings("/", without_base(base, "/environments/dev"));
    const other = "/environments/devx";

    try std.testing.expectEqualStrings(other, without_base(base, other));
    try std.testing.expectEqualStrings("/about", without_base("", "/about"));
}

test "resolve: the subdomain first, then the longest path, the path seen from inside" {
    const mounts = [_]Mount{
        .{
            .path = "/",
        },
        .{
            .path = "/newsletter",
        },
        .{
            .subdomain = "app",
        },
    };
    const domain = "example.com";

    const root = resolve(&mounts, domain, "example.com", "/about").?;
    try std.testing.expectEqual(@as(u32, 0), root.index);
    try std.testing.expectEqualStrings("/about", root.path);

    const letter = resolve(&mounts, domain, "example.com:8080", "/newsletter/issues").?;
    try std.testing.expectEqual(@as(u32, 1), letter.index);
    try std.testing.expectEqualStrings("/issues", letter.path);

    const bare = resolve(&mounts, domain, "example.com", "/newsletter").?;
    try std.testing.expectEqualStrings("/", bare.path);

    const near = resolve(&mounts, domain, "example.com", "/newsletters").?;
    try std.testing.expectEqual(@as(u32, 0), near.index);

    const sub = resolve(&mounts, domain, "APP.example.com:8080", "/newsletter").?;
    try std.testing.expectEqual(@as(u32, 2), sub.index);
    try std.testing.expectEqualStrings("/newsletter", sub.path);

    // Another subdomain, or no domain known, is the domain's own paths.
    for ([_][2][]const u8{
        .{ domain, "www.example.com" },
        .{ "", "app.example.com" },
        .{ domain, "a.app.example.com" },
    }) |pair| {
        try std.testing.expectEqual(@as(u32, 0), resolve(&mounts, pair[0], pair[1], "/").?.index);
    }

    const nothing_at_root = [_]Mount{.{
        .path = "/newsletter",
    }};
    try std.testing.expect(resolve(&nothing_at_root, domain, "example.com", "/") == null);
    try std.testing.expect(resolve(&.{}, domain, "example.com", "/") == null);
}

test "an app's address: under the project's for a path, before its host for a subdomain" {
    var buffer: [128]u8 = undefined;

    const base = "https://example.com";
    try std.testing.expectEqualStrings(base, url(&buffer, base, .{
        .path = "/",
    }).?);
    const letter = url(&buffer, base, .{
        .path = "/newsletter",
    }).?;
    try std.testing.expectEqualStrings("https://example.com/newsletter", letter);
    const sub = url(&buffer, "http://localhost:8080", .{
        .subdomain = "app",
    }).?;
    try std.testing.expectEqualStrings("http://app.localhost:8080", sub);
    try std.testing.expect(url(&buffer, "example.com", .{
        .path = "/",
    }) == null);
    try std.testing.expect(url(buffer[0..4], base, .{
        .path = "/",
    }) == null);

    try std.testing.expectEqualStrings("example.com", domain_of("https://example.com:8443/x"));
    try std.testing.expectEqualStrings("localhost", domain_of("http://localhost:8080"));
    try std.testing.expectEqualStrings("", domain_of("nothing"));
}

/// Where an app answers, from the site's origin (`https://example.com`) and its mount:
/// `https://example.com/shop`, or `https://shop.example.com` for a subdomain.
pub fn app_address(
    arena: std.mem.Allocator,
    origin: []const u8,
    mount: Mount,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(valid_mount(mount));
    std.debug.assert(origin.len > 0);

    const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return arena.dupe(u8, origin);

    return switch (mount) {
        .path => std.mem.concat(arena, u8, &.{ origin, base_path(mount) }),
        .subdomain => |name| std.mem.concat(arena, u8, &.{
            origin[0 .. scheme_end + 3],
            name,
            ".",
            origin[scheme_end + 3 ..],
        }),
    };
}

test "an app's address: its mount under the site's origin" {
    var buffer: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const arena = fixed.allocator();

    try std.testing.expectEqualStrings("https://example.com/shop", try app_address(
        arena,
        "https://example.com",
        .{
            .path = "/shop",
        },
    ));
    try std.testing.expectEqualStrings("https://example.com", try app_address(
        arena,
        "https://example.com",
        .{
            .path = "/",
        },
    ));
    try std.testing.expectEqualStrings("https://shop.example.com", try app_address(
        arena,
        "https://example.com",
        .{
            .subdomain = "shop",
        },
    ));
}

test "every candidate of a srcset carries the base" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const markup = "<img srcset=\"/media/a.jpg 1x, /media/b.jpg 2x, https://e.com/c.jpg 3x\">";
    const under = try markup_under(arena, "/branches/menu", "/branches/menu", markup);

    try std.testing.expectEqualStrings("<img srcset=\"/branches/menu/media/a.jpg 1x, " ++
        "/branches/menu/media/b.jpg 2x, https://e.com/c.jpg 3x\">", under);
}
