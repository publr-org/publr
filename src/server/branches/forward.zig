//! The paths a copy is reached under, on the site's own addresses: `/branches/<name>/…` (and
//! `/environments/<name>/…`), its admin's included. The site's server passes each request
//! there to the copy's server as it came, and its answer back (`server/forward.zig`); a copy
//! at rest is started first. Where something in front routes copies itself, these paths
//! never reach the site's server.
const std = @import("std");
const route = @import("../../sdk/plugin/route.zig");
const place = @import("place.zig");
const reach = @import("reach.zig");
const state = @import("state.zig");
const branch = @import("../../operations/branch.zig");
const context_of = @import("../../sdk/plugin/context.zig").host_of;

/// Core's own: no plugin names them.
pub const forwards = [_]route.DeclaredForward{
    .{
        .owner = "",
        .forward = .{
            .prefix = "/branches/",
            .port = &port_of,
        },
    },
    .{
        .owner = "",
        .forward = .{
            .prefix = "/environments/",
            .port = &port_of,
        },
    },
};
/// A copy named by a path: its kind, from the path's first segment, and its name.
pub const Asked = struct {
    kind: place.Kind,
    name: []const u8,
};

/// The copy `/branches/<name>/…` names; null for a path that names none.
pub fn asked_of(path: []const u8) ?Asked {
    std.debug.assert(path.len <= 1 << 16);

    if (path.len < 2 or path[0] != '/') {
        return null;
    }

    var segments = std.mem.splitScalar(u8, path[1..], '/');
    const dir = segments.next() orelse return null;
    const kind = place.kind_of_dir(dir) orelse return null;
    const named = segments.next() orelse return null;
    const name = named[0 .. std.mem.indexOfAny(u8, named, "?#") orelse named.len];

    if (!place.valid_name(name)) {
        return null;
    }

    return .{
        .kind = kind,
        .name = name,
    };
}

/// The port of the server answering the copy `path` names; null when the path names no copy
/// here, or the copy this server is. Never waited for (`reach.zig`): `error.Starting` until
/// it listens, and the request asks again in a moment (`server/forward.zig`).
fn port_of(context: *route.Context, path: []const u8) anyerror!?u16 {
    std.debug.assert(path.len > 0);

    const host = state.of_context(context) orelse return null;
    const asked = asked_of(path) orelse return null;
    const arena = context.arena();
    const found = try host.locate(arena, asked.name) orelse return null;

    if (found.kind != asked.kind or std.mem.eql(u8, asked.name, host.current_name())) {
        return null;
    }

    const live = try branch.live_of(context_of(try context.system()).inner);

    return try reach.reach(host, arena, asked.name, live, true);
}

test "a path names a copy by its kind's folder and its name" {
    const asked = asked_of("/branches/add-courses/admin/content").?;

    try std.testing.expectEqual(place.Kind.branch, asked.kind);
    try std.testing.expectEqualStrings("add-courses", asked.name);
    try std.testing.expectEqualStrings("staging", asked_of("/environments/staging").?.name);
    try std.testing.expectEqualStrings("x", asked_of("/branches/x?y=1").?.name);
    try std.testing.expect(asked_of("/branches/") == null);
    try std.testing.expect(asked_of("/branches/Upper/") == null);
    try std.testing.expect(asked_of("/branches/../etc") == null);
    try std.testing.expect(asked_of("/admin/branches/x") == null);
    try std.testing.expect(asked_of("/") == null);
}
