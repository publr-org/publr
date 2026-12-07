//! What an installed plugin adds to every page (`site.output`), on the test plugin `sampler`:
//! its pieces asked for a page's facts and written by core, escaped and sanitized.
const std = @import("std");
const site_output = @import("../../sdk/site_output.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const module = @embedFile("sandboxed_plugin_sampler");

const Written = struct {
    head: []const u8,
    end: []const u8,
};

fn written(scenario: *Scenario, page: site_output.Page) !Written {
    var ctx = scenario.ctx(.anonymous);
    const pieces = try site_output.collect(&ctx, page);
    var head: std.Io.Writer.Allocating = .init(ctx.arena);
    var end: std.Io.Writer.Allocating = .init(ctx.arena);

    std.debug.assert(page.path.len > 0);

    try site_output.write_head(&head.writer, pieces);
    try site_output.write_end(ctx.arena, &end.writer, pieces);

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
