//! What an installed plugin adds to every page (`site.output`), on the test plugin `sampler`:
//! its pieces asked for a page's facts and written by core, escaped and sanitized.
const std = @import("std");
const site_output = @import("../../sdk/site_output.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const registry = @import("../registry.zig");
const store = @import("../../store.zig");
const site_script = @import("../../operations/site_script.zig");
const provider = @import("../../operations/provider.zig");

const Scenario = scenarios.Scenario;
const module = @embedFile("sandboxed_plugin_sampler");

const Written = struct {
    head: []const u8,
    end: []const u8,
};

fn written(scenario: *Scenario, page: site_output.Page) !Written {
    var ctx = scenario.ctx(.anonymous);
    const output = try site_output.collect(&ctx, page);
    var head: std.Io.Writer.Allocating = .init(ctx.arena);
    var end: std.Io.Writer.Allocating = .init(ctx.arena);

    std.debug.assert(page.path.len > 0);

    try site_output.write_head(&head.writer, output.pieces);
    try site_output.write_end(ctx.arena, &end.writer, output);

    return .{
        .head = head.written(),
        .end = end.written(),
    };
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "site output: an installed provider's pieces reach the page, escaped, never its script" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const before = try written(&scenario, .{
        .app = "www",
        .path = "/",
    });

    try std.testing.expectEqualStrings("", before.head);
    try std.testing.expectEqualStrings("", before.end);

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(&scenario, "sampler");

    const post = try written(&scenario, .{
        .app = "www",
        .path = "/posts/hello",
        .type = "post",
        .record = "01",
        .title = "Fish & <chips>",
    });

    try std.testing.expect(has(
        post.head,
        "<meta property=\"og:title\" content=\"Fish &amp; &lt;chips&gt;\">",
    ));
    try std.testing.expect(has(post.head, "<link rel=\"canonical\" href=\"/posts/hello\">"));
    try std.testing.expect(has(post.head, "<script type=\"application/ld+json\">{"));
    try std.testing.expect(has(post.head, "\"name\":\"Fish \\u0026 \\u003cchips\\u003e\""));
    try std.testing.expect(!has(post.head, "<chips>"));
    try std.testing.expect(has(post.end, "Sampled <b>here</b></p>"));
    try std.testing.expect(!has(post.end, "<script"));

    const lost = try written(&scenario, .{
        .app = "www",
        .path = "/404",
        .not_found = true,
    });

    try std.testing.expectEqualStrings("<meta name=\"robots\" content=\"noindex\">", lost.head);
    try std.testing.expectEqualStrings("", lost.end);
}

fn script_call(scenario: *Scenario, comptime Operation: type, script: []const u8) !void {
    var admin = scenario.ctx(scenarios.admin);

    std.debug.assert(script.len > 0);

    _ = try registry.SDK.dispatch(&admin, Operation, .{
        .plugin = "sampler",
        .script = script,
    });
}

test "site output: a script reaches pages once approved as it is, and leaves when revoked" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(&scenario, "sampler");

    const page: site_output.Page = .{
        .app = "www",
        .path = "/posts/hello",
    };
    const before = try written(&scenario, page);

    try std.testing.expect(!has(before.end, "<script"));
    try std.testing.expect(has(before.end, "Sampled <b>here</b>"));

    try script_call(&scenario, site_script.Approve, "hello");

    const one = try written(&scenario, page);

    try std.testing.expect(has(one.end, "<script data-page=\"/posts/hello\">console.log("));
    try std.testing.expect(!has(one.end, "pixel.js"));

    try script_call(&scenario, site_script.Approve, "pixel");

    const both = try written(&scenario, page);

    try std.testing.expect(has(
        both.end,
        "<script src=\"https://cdn.sampler.example/pixel.js\" defer></script>",
    ));

    // An approval kept for another address or file reads as none.
    const stale: [64]u8 = @splat('0');
    const system = scenario.ctx(.system);

    try store.settings.set(system.db, "site_script.sampler.pixel", &stale, 0);
    try std.testing.expect(!has((try written(&scenario, page)).end, "pixel.js"));

    try script_call(&scenario, site_script.Revoke, "hello");

    const none = try written(&scenario, page);

    try std.testing.expect(!has(none.end, "<script"));
    const unknown = script_call(&scenario, site_script.Approve, "nope");

    try std.testing.expectError(error.NotFound, unknown);

    var listing = scenario.ctx(scenarios.admin);
    const listed = try registry.SDK.dispatch(&listing, site_script.List, .{
        .plugin = "sampler",
    });

    try std.testing.expectEqual(2, listed.scripts.len);
    try std.testing.expect(!listed.scripts[0].approved and listed.scripts[0].file_bytes > 0);
    try std.testing.expectEqualStrings(
        "https://cdn.sampler.example/pixel.js",
        listed.scripts[1].src,
    );
}

test "site output: no provider choice, the plugin's own switch is the only one" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(&scenario, "sampler");

    const page: site_output.Page = .{
        .app = "www",
        .path = "/",
    };

    // A choice kept from before is not read: the pieces still come.
    const system = scenario.ctx(.system);

    try store.settings.set(
        system.db,
        "providers.site.output",
        "{\"order\":[],\"off\":[\"sampler\"]}",
        0,
    );
    try std.testing.expect(has((try written(&scenario, page)).end, "Sampled <b>here</b>"));

    var admin = scenario.ctx(scenarios.admin);
    const refused = registry.SDK.dispatch(&admin, provider.Set, .{
        .contract = "site.output",
        .off = &.{"sampler"},
    });

    try std.testing.expectError(error.Invalid, refused);
}
