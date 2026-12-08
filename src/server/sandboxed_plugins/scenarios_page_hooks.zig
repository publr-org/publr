//! An installed plugin's request hook, on the test plugin `splitter`: it runs as the plugin
//! on every page while it holds `request.dimension`, sees only its own cookies, and what it
//! chose and set is taken back when it fails.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const PageRequest = sdk.page_request.PageRequest;

const Sent = struct {
    query: []const u8,
    cookie: []const u8,

    fn header_of(source: *const anyopaque, name: []const u8) ?[]const u8 {
        const sent: *const Sent = @ptrCast(@alignCast(source));

        std.debug.assert(name.len > 0);

        if (std.ascii.eqlIgnoreCase(name, "cookie")) {
            return sent.cookie;
        }

        return if (std.ascii.eqlIgnoreCase(name, "authorization")) "Bearer secret" else null;
    }
};

fn installed(scenario: *Scenario, granted: bool) !void {
    std.debug.assert(scenario.path.len > 0);

    _ = try scenarios_remotes.put(
        scenario,
        "splitter.wasm",
        @embedFile("sandboxed_plugin_splitter"),
    );

    var enabling = scenario.ctx(.system);
    _ = try registry.SDK.dispatch(&enabling, plugin_operations.Enable, .{
        .names = &.{"splitter"},
        .grants = &.{.{
            .key = "request.dimension",
            .on = granted,
        }},
    });
}

/// The page `/about` as a visitor sends it, through the installed hooks.
fn hooked(scenario: *Scenario, sent: *const Sent) PageRequest {
    std.debug.assert(sent.query.len < 1024);

    const sandboxed = scenario.host.sandboxed_plugins();
    var ctx = scenario.ctx(.system);
    var page: PageRequest = .{
        .path_text = "/about",
        .query_text = sent.query,
        .header_of = Sent.header_of,
        .source = sent,
    };

    sandboxed.page_hooks(&ctx, &page);

    return page;
}

test "an installed request hook chooses its variation and keeps it in its own cookie" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario, true);
    try std.testing.expect(scenario.host.sandboxed_plugins().page_hooked());

    const sent: Sent = .{
        .query = "splitter=b",
        .cookie = "publr_session=secret; splitter=a",
    };
    const page = hooked(&scenario, &sent);

    try std.testing.expectEqual(@as(usize, 1), page.chosen_list().len);
    try std.testing.expectEqualStrings("splitter", page.chosen_list()[0].plugin);
    try std.testing.expectEqualStrings("splitter", page.chosen_list()[0].dimension);
    try std.testing.expectEqualStrings("b", page.chosen_list()[0].code);
    // Its own cookie, and no word of the session cookie or the Authorization header: it
    // was never handed them.
    try std.testing.expectEqual(@as(usize, 1), page.cookie_list().len);
    try std.testing.expectEqualStrings("splitter", page.cookie_list()[0].name);
    try std.testing.expectEqualStrings("b", page.cookie_list()[0].value);
}

test "an installed request hook that fails leaves nothing on the page" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario, true);

    const sent: Sent = .{
        .query = "splitter=b&splitter_fail=1",
        .cookie = "",
    };
    const page = hooked(&scenario, &sent);

    try std.testing.expectEqual(@as(usize, 0), page.chosen_list().len);
    try std.testing.expectEqual(@as(usize, 0), page.cookie_list().len);
}

test "an installed request hook without request.dimension never runs" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario, false);
    try std.testing.expect(!scenario.host.sandboxed_plugins().page_hooked());

    const sent: Sent = .{
        .query = "splitter=b",
        .cookie = "",
    };
    const page = hooked(&scenario, &sent);

    try std.testing.expectEqual(@as(usize, 0), page.chosen_list().len);
    try std.testing.expectEqual(@as(usize, 0), page.cookie_list().len);
}

test "another plugin's dimension an installed hook names is handed back, and core drops it" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario, true);

    const sent: Sent = .{
        .query = "splitter=b&splitter_reach=1",
        .cookie = "",
    };
    const page = hooked(&scenario, &sent);

    // Kept under the plugin that chose it: the page's reading counts only a dimension the
    // choosing plugin declares (`adapters/apps/request_hooks.zig`, `chosen_of`).
    try std.testing.expectEqual(@as(usize, 2), page.chosen_list().len);
    try std.testing.expectEqualStrings("sampler_edition", page.chosen_list()[1].dimension);
    try std.testing.expectEqualStrings("splitter", page.chosen_list()[1].plugin);
}

test "a page is read in a plugin's own dimension only, while it holds request.dimension" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try installed(&scenario, true);

    const page_hooks = @import("../../adapters/apps/request_hooks.zig");
    const chosen = [_]sdk.page_request.Choice{
        .{
            .plugin = "splitter",
            .dimension = "splitter",
            .code = "b",
        },
        // Another plugin naming the splitter's dimension: not its own.
        .{
            .plugin = "intruder",
            .dimension = "splitter",
            .code = "b",
        },
        // The main value: the page as it is.
        .{
            .plugin = "splitter",
            .dimension = "splitter",
            .code = "",
        },
    };
    var reading = scenario.ctx(.system);
    const read = try page_hooks.chosen_of(&reading, &chosen);

    try std.testing.expectEqual(@as(usize, 1), read.len);
    try std.testing.expectEqualStrings("splitter", read[0].dimension);
    try std.testing.expectEqualStrings("b", read[0].code);

    // The administrator switches the permission off: what the plugin chooses counts no more.
    var saving = scenario.ctx(.system);
    _ = try registry.SDK.dispatch(&saving, plugin_operations.SetGrant, .{
        .name = "splitter",
        .key = "request.dimension",
        .on = false,
    });

    var after = scenario.ctx(.system);
    const switched_off = try page_hooks.chosen_of(&after, chosen[0..1]);

    try std.testing.expectEqual(@as(usize, 0), switched_off.len);
    try std.testing.expect(!scenario.host.sandboxed_plugins().page_hooked());
}
