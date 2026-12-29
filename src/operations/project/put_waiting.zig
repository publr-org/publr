//! The units a write put with `more` (`project.put`), waiting to land with its last call: one
//! row each in a table of the connection's own (`store.put_waiting`), what each was before it
//! was put, so a write of any size keeps none of them in memory between its calls.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const waiting = store.put_waiting;

/// `id` waits to land, `before` what it was.
pub fn keep(ctx: *Ctx, comptime Before: type, id: []const u8, before: Before) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    // What a unit was, kept in the connection's own table until the write's last call reads
    // it back (`land_each`).
    // JSON at the edge: written and read only by this file.
    const text = std.json.Stringify.valueAlloc(ctx.arena, before, .{}) catch {
        return error.OutOfMemory;
    };

    try waiting.keep(ctx.db, id, text);
}

/// Each unit waiting landed by `land`, in the order they were put, each in memory given back
/// before the next (`working`, as `project.put` lands its own); then none waits.
pub fn land_each(
    ctx: *Ctx,
    comptime Before: type,
    working: anytype,
    comptime land: fn (*Ctx, []const u8, Before) Error!void,
) Error!void {
    std.debug.assert(ctx.db.transaction_depth >= 1);

    var after: i64 = 0;

    while (true) {
        const begun = working.begin(ctx);
        defer working.end(ctx);

        const next = try waiting.next_after(ctx.db, ctx.arena, after) orelse break;

        after = next.order;
        try land(ctx, next.id, try before_of(ctx, Before, next.before));
        working.given_back(begun);
    }

    try waiting.clear(ctx.db);

    std.debug.assert(after >= 0);
}

fn before_of(ctx: *Ctx, comptime Before: type, text: []const u8) Error!Before {
    std.debug.assert(text.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    // JSON at the edge: written by `keep` into the connection's own table.
    return std.json.parseFromSliceLeaky(Before, ctx.arena, text, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };
}
