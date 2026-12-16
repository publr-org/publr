//! The site's time zone as pages read it: `Publr.build.date` writes a moment on its clock, so a
//! page that does depends on it and is built again when it changes.
const std = @import("std");
const sdk = @import("../sdk.zig");
const deps = @import("../lib/deps.zig");
const jobs = @import("jobs.zig");

const Index = deps.Index;

pub const dependency_key = "setting:" ++ jobs.zone_key;

/// The rule of the site's time zone; UTC's while none is set.
pub const rule = jobs.zone_rule;

/// Built pages that wrote a moment on the site's clock are built again.
pub fn changed(ctx: *sdk.Ctx) void {
    std.debug.assert(dependency_key.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };

    // Dropped error: the context says so (`dependency_failure`), and the write stands.
    index.invalidate(&.{dependency_key}, ctx.now_ms) catch {
        ctx.dependency_failure = true;
    };
}

test "choosing the site's zone raises its key, so pages that wrote a moment rebuild" {
    const registry = @import("../server/registry.zig");
    const job = @import("../operations/job.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    var index: Index = .{
        .db = system.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };
    const start = (try index.changes_since(system.arena, 0)).revision;

    try std.testing.expectEqualStrings("UTC0", try rule(&system));
    try std.testing.expectError(error.Invalid, registry.SDK.dispatch(&system, job.SetTimeZone, .{
        .time_zone = "Mars/Olympus",
    }));
    try std.testing.expectEqual(start, (try index.changes_since(system.arena, start)).revision);

    _ = try registry.SDK.dispatch(&system, job.SetTimeZone, .{
        .time_zone = "Europe/Warsaw",
    });
    const raised = try index.changes_since(system.arena, start);

    try std.testing.expectEqual(@as(usize, 1), raised.keys.len);
    try std.testing.expectEqualStrings(dependency_key, raised.keys[0]);
    try std.testing.expectEqualStrings("CET-1CEST,M3.5.0,M10.5.0/3", try rule(&system));
}

test "an older name kept as a link is taken as its zone, and kept by that zone's name" {
    const registry = @import("../server/registry.zig");
    const job = @import("../operations/job.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    _ = try registry.SDK.dispatch(&system, job.SetTimeZone, .{
        .time_zone = "US/Pacific",
    });
    const chosen = try registry.SDK.dispatch(&system, job.TimeZone, .{});

    try std.testing.expectEqualStrings("America/Los_Angeles", chosen.name);
    try std.testing.expectEqualStrings("PST8PDT,M3.2.0,M11.1.0", try rule(&system));
}
