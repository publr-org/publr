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

    // Approved, but its required setting is empty: still off the page.
    try std.testing.expect(!has((try written(&scenario, page)).end, "pixel.js"));

    var owner = scenario.ctx(scenarios.admin);
    const set = try registry.SDK.dispatch(&owner, site_script.Set, .{
        .plugin = "sampler",
        .script = "pixel",
        .values = &.{.{
            .name = "account",
            .value = "A 1&",
        }},
    });

    try std.testing.expect(set.ready);

    const both = try written(&scenario, page);

    try std.testing.expect(has(
        both.end,
        "<script src=\"https://cdn.sampler.example/pixel.js?account=A%201%26\" defer " ++
            "data-account=\"A 1&amp;\"></script>",
    ));

    // A setting the script does not declare is refused.
    var stranger = scenario.ctx(scenarios.admin);
    const unknown_setting = registry.SDK.dispatch(&stranger, site_script.Set, .{
        .plugin = "sampler",
        .script = "pixel",
        .values = &.{.{
            .name = "nope",
            .value = "x",
        }},
    });

    try std.testing.expectError(error.Invalid, unknown_setting);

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
        "https://cdn.sampler.example/pixel.js?account={account}",
        listed.scripts[1].src,
    );
    try std.testing.expectEqualStrings(
        "https://cdn.sampler.example/pixel.js?account=A%201%26",
        listed.scripts[1].address,
    );
    try std.testing.expectEqual(2, listed.scripts[1].settings.len);
    try std.testing.expect(listed.scripts[1].settings[0].required);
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

/// A site of three pages, its not-found page among them, as the apps would list them.
const FakeApps = struct {
    const pages = [_]@import("../../sdk/context.zig").SitePage{
        .{
            .page = .{
                .app = "www",
                .path = "/",
            },
            .address = "/",
        },
        .{
            .page = .{
                .app = "www",
                .path = "/posts/hello",
                .type = "post",
                .record = "r1",
                .title = "Hello",
            },
            .address = "/posts/hello",
        },
        .{
            .page = .{
                .app = "www",
                .path = "/404",
                .not_found = true,
            },
            .address = "/404",
        },
    };

    fn listed(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) anyerror![]const @import("../../sdk/context.zig").SitePage {
        _ = context;
        _ = arena;

        return &pages;
    }

    fn reload(context: *anyopaque) ?[]const u8 {
        _ = context;

        return null;
    }

    fn warnings(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8 {
        _ = context;
        _ = arena;

        return &.{};
    }

    fn folder(self: *FakeApps) @import("../../sdk/context.zig").AppsFolder {
        return .{
            .context = self,
            .dir = "apps",
            .reload = &reload,
            .warnings = &warnings,
            .pages = &listed,
        };
    }
};

test "site output: a script's pages are every page it goes on, built or not, once it is on" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(&scenario, "sampler");

    var apps: FakeApps = .{};
    var off = scenario.ctx(scenarios.admin);

    off.apps = apps.folder();

    // Not enabled: on no page, though the plugin places it on two.
    const none = try registry.SDK.dispatch(&off, site_script.Pages, .{
        .plugin = "sampler",
        .script = "hello",
    });

    try std.testing.expectEqual(0, none.pages.len);
    try std.testing.expectEqualStrings("", none.next);

    try script_call(&scenario, site_script.Approve, "hello");

    var on = scenario.ctx(scenarios.admin);

    on.apps = apps.folder();

    // Every page it goes on, none built; the not-found page, where the plugin places none,
    // left out.
    const all = try registry.SDK.dispatch(&on, site_script.Pages, .{
        .plugin = "sampler",
        .script = "hello",
    });

    try std.testing.expectEqual(2, all.pages.len);
    try std.testing.expectEqualStrings("/", all.pages[0].path);
    try std.testing.expectEqualStrings("/posts/hello", all.pages[1].path);
    try std.testing.expectEqualStrings("", all.next);

    // A page at a time: the next starts after the pages asked.
    var paged = scenario.ctx(scenarios.admin);

    paged.apps = apps.folder();

    const first = try registry.SDK.dispatch(&paged, site_script.Pages, .{
        .plugin = "sampler",
        .script = "hello",
        .limit = 1,
    });

    try std.testing.expectEqual(1, first.pages.len);
    try std.testing.expectEqualStrings("1", first.next);

    var rest = scenario.ctx(scenarios.admin);

    rest.apps = apps.folder();

    const second = try registry.SDK.dispatch(&rest, site_script.Pages, .{
        .plugin = "sampler",
        .script = "hello",
        .after = first.next,
        .limit = 1,
    });

    try std.testing.expectEqual(1, second.pages.len);
    try std.testing.expectEqualStrings("/posts/hello", second.pages[0].path);

    // Approved, but missing a required setting: on no page.
    try script_call(&scenario, site_script.Approve, "pixel");

    var waiting = scenario.ctx(scenarios.admin);

    waiting.apps = apps.folder();

    const unset = try registry.SDK.dispatch(&waiting, site_script.Pages, .{
        .plugin = "sampler",
        .script = "pixel",
    });

    try std.testing.expectEqual(0, unset.pages.len);
}
