//! A visitor's language on a site in two of them, on the test plugin `bilingual`: a first page
//! goes to the browser's language and the one read is kept in a cookie, unless the plugin's
//! list says no; and the list is asked for once per request, whatever the page then decides.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const http = @import("../../lib/http.zig");
const apps = @import("../../adapters/apps.zig");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const Host = @import("../sandboxed_plugins.zig").Host;

/// The fixture apps served with one plugin installed.
pub const Site = struct {
    harness: apps.Harness,
    temporary: std.testing.TmpDir,
    host: Host,

    pub fn init(site: *Site, module: []const u8) !void {
        std.debug.assert(module.len > 0);

        try site.harness.init(.{});
        errdefer site.harness.deinit();

        site.temporary = std.testing.tmpDir(.{});
        errdefer site.temporary.cleanup();

        try site.temporary.dir.writeFile(std.testing.io, .{
            .sub_path = "added.wasm",
            .data = module,
        });

        const arena = site.harness.arena_state.allocator();
        const root = try site.temporary.dir.realPathFileAlloc(std.testing.io, ".", arena);
        const dir = try std.fmt.allocPrint(arena, "{s}/plugins", .{root});

        try site.host.init(std.testing.allocator, std.testing.io, dir);
        errdefer site.host.deinit();

        var operator = site.system();
        const added = try registry.SDK.dispatch(&operator, plugin_operations.Add, .{
            .file = try std.fmt.allocPrint(arena, "{s}/added.wasm", .{root}),
        });

        _ = try registry.SDK.dispatch(&operator, plugin_operations.Enable, .{
            .names = &.{added.name},
        });
        site.harness.flow.project.sandboxed_plugins = site.host.sandboxed_plugins();
    }

    pub fn deinit(site: *Site) void {
        std.debug.assert(site.harness.flow.project.sandboxed_plugins != null);

        site.host.deinit();
        site.temporary.cleanup();
        site.harness.deinit();
    }

    pub fn system(site: *Site) sdk.Ctx {
        var ctx = site.harness.inner.ctx(.system);

        std.debug.assert(ctx.sandboxed_plugins == null);

        ctx.sandboxed_plugins = site.host.sandboxed_plugins();
        ctx.now_ms = sdk.context.wall_clock_ms(std.testing.io);

        return ctx;
    }

    /// The page at `path` for a Polish browser, `cookie` sent with it.
    pub fn get(site: *Site, path: []const u8, cookie: []const u8) !http.Response {
        std.debug.assert(path.len > 0);

        const head = try site.harness.flow.head("GET {s} HTTP/1.1\r\nHost: h\r\n" ++
            "Accept-Language: pl,en;q=0.5\r\nCookie: {s}\r\n\r\n", .{ path, cookie });

        site.host.request_begin();
        defer site.host.request_end();

        return site.harness.flow.call(head, "");
    }

    /// How often the last request entered the plugin.
    fn entered(site: *Site) u32 {
        const loaded = site.host.find_loaded("bilingual").?;

        std.debug.assert(loaded.instance == null);

        return loaded.counted.invocations;
    }
};

/// Whether a header called `name` (`Set-Cookie` may be there twice) keeps or follows the
/// visitor's language.
fn names_language(response: *const http.Response, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (response.headers[0..response.headers_len]) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name) and
            (std.mem.indexOf(u8, header.value, "publr_language") != null or
                std.mem.indexOf(u8, header.value, "Accept-Language") != null))
        {
            return true;
        }
    }

    return false;
}

test "a first page goes to the browser's language, and the one read is kept in a cookie" {
    var site: Site = undefined;
    // Made before core read `detect_language`: today's behaviour is what silence means.
    try site.init(@embedFile("sandboxed_plugin_bilingual"));
    defer site.deinit();

    const sent = try site.get("/", "a=b");

    try std.testing.expectEqual(.found, sent.status);
    try std.testing.expectEqualStrings("/pl", sent.header("Location").?);
    try std.testing.expect(names_language(&sent, "Vary"));
    try std.testing.expectEqual(@as(u32, 1), site.entered());

    const polish = try site.get("/pl", "a=b");

    try std.testing.expectEqual(.ok, polish.status);
    try std.testing.expect(names_language(&polish, "Set-Cookie"));
    try std.testing.expect(!names_language(&polish, "Vary"));
    // Once to find the page, once for its links in both languages.
    try std.testing.expectEqual(@as(u32, 2), site.entered());

    const english = try site.get("/", "publr_language=en");

    try std.testing.expectEqual(.ok, english.status);
    try std.testing.expect(!names_language(&english, "Set-Cookie"));
    try std.testing.expect(names_language(&english, "Vary"));
    try std.testing.expectEqual(@as(u32, 2), site.entered());
}

test "a list that says no: no sending on, no cookie, nothing that varies by browser" {
    var site: Site = undefined;
    try site.init(@embedFile("sandboxed_plugin_bilingual_next"));
    defer site.deinit();

    var ctx = site.system();
    const listed = try site_dimensions.addressed_list(&ctx);

    try std.testing.expectEqual(@as(usize, 2), listed.values.len);
    try std.testing.expect(!listed.detect_language);

    for ([_][]const u8{ "/", "/pl" }) |path| {
        const page = try site.get(path, "a=b");

        try std.testing.expectEqual(.ok, page.status);
        try std.testing.expect(!names_language(&page, "Set-Cookie"));
        try std.testing.expect(!names_language(&page, "Vary"));
        try std.testing.expectEqual(@as(u32, 2), site.entered());
    }
}
