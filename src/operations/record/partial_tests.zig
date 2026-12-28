//! Saving part of a group: `record.save` keeps the rest of it, its translations too; a caller
//! that means the group whole (a plugin's struct, an older version) empties what it leaves out.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const records = @import("../record.zig");
const types = @import("../content_type.zig");
const settings = @import("../settings.zig");
const snapshots = @import("../snapshot.zig");
const fixture = @import("fixture.zig");
const Json = @import("../../publr/operation.zig").Json;

const Ctx = sdk.Ctx;
const SDK = registry.SDK;

const hero: @import("../../model.zig").field.Def = .{
    .name = "hero",
    .label = "Hero",
    .kind = "group",
    .fields = &.{
        .{
            .name = "heading",
            .label = "Heading",
            .kind = "string",
            .dimensions = &.{"language"},
        },
        .{
            .name = "portrait",
            .label = "Portrait",
            .kind = "string",
        },
        .{
            .name = "points",
            .label = "Points",
            .kind = "repeater",
            .fields = &.{.{
                .name = "text",
                .label = "Text",
                .kind = "string",
            }},
        },
    },
};

const whole_hero = "\"hero\":{\"heading\":\"Cześć\",\"heading@language=en\":\"Hello\"," ++
    "\"portrait\":\"one\",\"points\":[{\"text\":\"a\"},{\"text\":\"b\"}]}";

fn page_type(ctx: *Ctx) !void {
    std.debug.assert(ctx.caller == .system);

    _ = try SDK.dispatch(ctx, types.Create, .{
        .definition = .{
            .handle = "landing",
            .name = "Landing",
            .fields = &.{
                .{
                    .name = "title",
                    .label = "Title",
                    .kind = "string",
                },
                hero,
            },
        },
    });
}

/// The record's copy being edited, as text: its hero alone.
fn hero_of(ctx: *Ctx, id: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    const got = try SDK.dispatch(ctx, records.Get, .{
        .id = id,
        .purpose = .edit,
    });
    const document = try got.document.tree(ctx.arena);
    const held = document.object.get("hero") orelse return "";

    return std.json.Stringify.valueAlloc(ctx.arena, held, .{});
}

fn save(ctx: *Ctx, id: []const u8, document: []const u8) !void {
    std.debug.assert(document.len > 0);

    _ = try SDK.dispatch(ctx, records.Save, .{
        .id = id,
        .document = try Json.from_text(ctx.arena, document),
    });
}

test "part of a group saved on a live record keeps the rest, its translations too" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try page_type(&system);

    const document = "{\"title\":\"Home\"," ++ whole_hero ++ "}";
    const id = (try fixture.published(&system, "landing", document)).id;

    try save(&system, id, "{\"hero\":{\"portrait\":\"two\"}}");
    try std.testing.expectEqualStrings(
        "{\"heading\":\"Cześć\",\"heading@language=en\":\"Hello\",\"portrait\":\"two\"," ++
            "\"points\":[{\"text\":\"a\"},{\"text\":\"b\"}]}",
        try hero_of(&system, id),
    );

    // Over the pending copy now: a list is the whole list, null empties one field.
    try save(&system, id, "{\"hero\":{\"points\":[{\"text\":\"c\"}],\"portrait\":null}}");
    try std.testing.expectEqualStrings(
        "{\"heading\":\"Cześć\",\"heading@language=en\":\"Hello\"," ++
            "\"points\":[{\"text\":\"c\"}]}",
        try hero_of(&system, id),
    );

    try save(&system, id, "{\"hero\":null}");
    try std.testing.expectEqualStrings("", try hero_of(&system, id));
}

test "an older version restored takes its groups whole" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try page_type(&system);

    const created = try SDK.dispatch(&system, records.Create, .{
        .type = "landing",
        .document = .example_of("{\"title\":\"Home\",\"hero\":{\"heading\":\"One\"}}"),
    });

    try save(&system, created.id, "{\"hero\":{\"portrait\":\"new\"}}");

    const listed = try SDK.dispatch(&system, snapshots.List, .{
        .id = created.id,
    });

    try std.testing.expect(listed.snapshots.len > 0);
    _ = try SDK.dispatch(&system, snapshots.Restore, .{
        .id = created.id,
        .seq = listed.snapshots[0].seq,
    });
    try std.testing.expectEqualStrings(
        "{\"heading\":\"One\"}",
        try hero_of(&system, created.id),
    );
}

test "a plugin saving its own record gives a group whole; part of settings keeps the rest" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try page_type(&system);

    const created = try SDK.dispatch(&system, records.Create, .{
        .type = "landing",
        .document = .example_of("{\"title\":\"Home\"," ++ whole_hero ++ "}"),
    });

    system.plugin = "landing_pages";
    _ = try SDK.dispatch(&system, records.Save, .{
        .id = created.id,
        .document = .example_of("{\"hero\":{\"heading\":\"Two\"}}"),
        .type = "landing",
    });
    system.plugin = "";
    try std.testing.expectEqualStrings(
        "{\"heading\":\"Two\"}",
        try hero_of(&system, created.id),
    );

    _ = try SDK.dispatch(&system, settings.Define, .{
        .definition = .{
            .name = "site",
            .label = "Site",
            .fields = &.{hero},
        },
    });

    for ([_][]const u8{ "{" ++ whole_hero ++ "}", "{\"hero\":{\"portrait\":\"two\"}}" }) |values| {
        _ = try SDK.dispatch(&system, settings.Save, .{
            .name = "site",
            .values = try Json.from_text(system.arena, values),
        });
    }

    const read = try SDK.dispatch(&system, settings.Get, .{
        .name = "site",
    });
    const text = try read.values.to_text(system.arena);

    try std.testing.expect(std.mem.indexOf(u8, text, "\"Hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"two\"") != null);
}
