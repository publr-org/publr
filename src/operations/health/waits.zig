//! Site Health's section on pages waiting on outside servers (`outside_waits`): listed,
//! kept as they are, counted.
const std = @import("std");
const public = @import("../../publr/operations/health/waits.zig");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Wait = public.Wait;
pub const open_ms = public.open_ms;

/// Cases seen at or after it still count; older ones closed by themselves.
fn since(ctx: *const Ctx) i64 {
    std.debug.assert(ctx.now_ms >= 0);

    return @max(ctx.now_ms - open_ms, 0);
}

/// How many cases count as problems now; with `page`, only that page's of `app`.
pub fn open(ctx: *Ctx, app: []const u8, page: []const u8) Error!u32 {
    std.debug.assert(page.len == 0 or app.len > 0);

    return store.outside_waits.open(ctx.db, since(ctx), app, page) catch error.Failed;
}

pub const Waits = struct {
    pub const shape = public.Waits;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const cases = store.outside_waits.list(ctx.db, ctx.arena, since(ctx)) catch {
            return error.Failed;
        };
        const waits = try ctx.arena.alloc(Wait, cases.len);

        for (cases, waits) |case, *wait| {
            wait.* = .{
                .app = case.app,
                .page = case.page,
                .plugin = case.plugin,
                .operation = case.operation,
                .times = @intCast(@min(case.times, std.math.maxInt(u32))),
                .longest_ms = @intCast(@min(case.longest_ms, std.math.maxInt(u32))),
                .last_at = case.last_at,
                .kept = case.kept_at > 0,
            };
        }

        return .{
            .waits = waits,
            .open = try open(ctx, "", ""),
        };
    }
};

pub const KeepWait = struct {
    pub const shape = public.KeepWait;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.page.len == 0 or in.plugin.len == 0) {
            return error.Invalid;
        }

        const key: store.outside_waits.Key = .{
            .app = in.app,
            .page = in.page,
            .plugin = in.plugin,
            .operation = in.operation,
        };
        // Kept is a time after 0, which means counting.
        const at = if (in.kept) @max(ctx.now_ms, 1) else 0;
        const found = store.outside_waits.keep(ctx.db, key, at) catch {
            return error.Failed;
        };

        if (!found) {
            return error.NotFound;
        }

        return .{
            .kept = in.kept,
        };
    }
};

test "a page's wait is listed, kept, and counts again when the keep is undone" {
    const registry = @import("../../server/registry.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    try store.outside_waits.note(system.db, .{
        .app = "www",
        .page = "content/deals.publr",
        .plugin = "crm",
        .operation = "crm.vip",
    }, 250, system.now_ms);

    const listed = try registry.SDK.dispatch(&system, Waits, .{});

    try std.testing.expectEqual(@as(usize, 1), listed.waits.len);
    try std.testing.expectEqual(@as(u32, 1), listed.open);
    try std.testing.expectEqual(@as(u32, 250), listed.waits[0].longest_ms);

    _ = try registry.SDK.dispatch(&system, KeepWait, .{
        .app = "www",
        .page = "content/deals.publr",
        .plugin = "crm",
        .operation = "crm.vip",
    });
    try std.testing.expectEqual(@as(u32, 0), (try registry.SDK.dispatch(&system, Waits, .{})).open);

    _ = try registry.SDK.dispatch(&system, KeepWait, .{
        .app = "www",
        .page = "content/deals.publr",
        .plugin = "crm",
        .operation = "crm.vip",
        .kept = false,
    });
    try std.testing.expectEqual(@as(u32, 1), (try registry.SDK.dispatch(&system, Waits, .{})).open);

    const missing = registry.SDK.dispatch(&system, KeepWait, .{
        .app = "www",
        .page = "content/other.publr",
        .plugin = "crm",
    });

    try std.testing.expectError(error.NotFound, missing);
}
