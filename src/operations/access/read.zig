//! How a read without a staff grant meets access: the reader's who keys and the live
//! statuses, as the list's SQL filter takes them, and one record's answer.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

/// The filter's two values: the reader's who keys and the statuses that are live, each a
/// JSON array.
pub const Filter = struct {
    keys_json: []const u8,
    live_json: []const u8,
};

/// The filter for `granted`; null for a staff read, which access never narrows.
pub fn filter_of(ctx: *Ctx, granted: *const Grant) Error!?Filter {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    const reader = granted.reader orelse return null;
    const keys = try reader.keys(ctx.arena);

    return .{
        .keys_json = try sdk.stringify(ctx.arena, keys),
        .live_json = try live_json(ctx),
    };
}

/// The statuses that open a row, as a JSON array.
pub fn live_json(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    var live: std.ArrayList([]const u8) = .empty;

    for (statuses(ctx)) |status| {
        if (status.live) {
            live.append(ctx.arena, status.id) catch return error.OutOfMemory;
        }
    }

    std.debug.assert(live.items.len > 0);

    return sdk.stringify(ctx.arena, live.items);
}

/// Every status rows may take: core's, then what plugins add.
pub fn statuses(ctx: *const Ctx) []const model.access.Status {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(model.access.core_statuses.len > 0);

    return &model.access.core_statuses;
}

/// Whether the record `id` is open to the reader of `granted`; always for a staff read.
pub fn opens(ctx: *Ctx, granted: *const Grant, id: []const u8) Error!bool {
    std.debug.assert(granted.allows());
    std.debug.assert(id.len > 0);

    const filter = try filter_of(ctx, granted) orelse return true;

    return store.access.opens(ctx.db, id, filter.keys_json, filter.live_json);
}

/// Why `granted`'s reader may not open a record that is there and live.
pub fn closed(granted: *const Grant) model.access.Closed {
    std.debug.assert(granted.allows());

    const reader = granted.reader orelse return .access;

    return model.access.closed_reason(reader);
}
