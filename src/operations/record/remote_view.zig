//! A record read by a plugin that describes its type with `publr.remote.record`: only the
//! fields it lists come back (the type's own, and groups other plugins it names register on
//! it), the others are never handed to it; while that remote is off (its plugin is not
//! there, or it does not fit) the read answers `Unavailable`.
const std = @import("std");
const sdk = @import("../../sdk.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Grant = sdk.Grant;

/// `document` as the reading plugin may see it, for a record of the type `handle`: in
/// place, the fields it may not see left out.
pub fn view(
    ctx: *Ctx,
    granted: *const Grant,
    handle: []const u8,
    document: *std.json.Value,
) Error!void {
    std.debug.assert(handle.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const fields = granted.remote_fields(handle) orelse return;

    if (ctx.sandboxed_plugins) |sandboxed| {
        if (sandboxed.remote_off(granted.remote_user, handle)) |why| {
            sdk.trail.switched_off(ctx, granted.remote_user, handle, why);

            return error.Unavailable;
        }
    }

    if (document.* != .object) {
        return error.Invalid;
    }

    var kept: std.json.ObjectMap = .empty;

    for (fields) |field| {
        if (document.object.get(field.name)) |value| {
            kept.put(ctx.arena, field.name, value) catch return error.OutOfMemory;
        }
    }

    document.* = .{
        .object = kept,
    };
}

/// `view` over a list's documents, in place, each as the value it is.
pub fn view_all(
    ctx: *Ctx,
    granted: *const Grant,
    records: []const @import("../record.zig").Record,
    documents: []std.json.Value,
) Error!void {
    std.debug.assert(records.len == documents.len);

    if (granted.remotes.len == 0) {
        return;
    }

    for (records, documents) |record, *document| {
        const fields = granted.remote_fields(record.type) orelse continue;

        if (ctx.sandboxed_plugins) |sandboxed| {
            if (sandboxed.remote_off(granted.remote_user, record.type)) |why| {
                sdk.trail.switched_off(ctx, granted.remote_user, record.type, why);

                return error.Unavailable;
            }
        }

        if (document.* != .object) {
            return error.Invalid;
        }

        var kept: std.json.ObjectMap = .empty;

        for (fields) |field| {
            if (document.object.get(field.name)) |value| {
                kept.put(ctx.arena, field.name, value) catch return error.OutOfMemory;
            }
        }

        document.* = .{
            .object = kept,
        };
    }
}

test "a remote record's read keeps only the listed fields" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const granted: Grant = .{
        .remote_user = "cart",
        .remotes = &.{.{
            .kind = .record,
            .name = "products.variant",
            .fields = &.{.{
                .name = "sku",
                .holds = .text,
            }},
        }},
    };
    const document =
        \\{"sku":"A-1","price":{"PLN":1200},"secret_note":"x"}
    ;

    const seen = try viewed(&ctx, &granted, "products.variant", document);
    try std.testing.expectEqualStrings("{\"sku\":\"A-1\"}", seen);

    const other = try viewed(&ctx, &granted, "products.product", document);
    try std.testing.expectEqualStrings(document, other);
}

test "a remote record's read keeps a listed group another plugin registers on the type" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const granted: Grant = .{
        .remote_user = "kitchen",
        .remotes = &.{.{
            .kind = .record,
            .name = "products.variant",
            .fields = &.{
                .{
                    .name = "sku",
                    .holds = .text,
                },
                .{
                    .name = "restaurant_menu",
                    .holds = .group,
                },
            },
        }},
    };
    const document =
        \\{"sku":"A-1","restaurant_menu":{"course":"main"},"shipping":{"weight":2}}
    ;

    const seen = try viewed(&ctx, &granted, "products.variant", document);
    try std.testing.expectEqualStrings(
        "{\"sku\":\"A-1\",\"restaurant_menu\":{\"course\":\"main\"}}",
        seen,
    );
}

/// `view` over a document's text, written back: what the tests compare.
fn viewed(ctx: *Ctx, granted: *const Grant, handle: []const u8, text: []const u8) ![]const u8 {
    std.debug.assert(text.len > 0);

    // JSON at the edge: the test hands a document in as text and reads it back as text.
    var tree = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{});

    try view(ctx, granted, handle, &tree);

    // JSON at the edge: the test compares what is left as text.
    return std.json.Stringify.valueAlloc(ctx.arena, tree, .{});
}
