//! Site access at the door: before any page, island, action or file of a copy of the site
//! goes out, whether this visitor may enter it at all (`access.site`). Open lets everyone
//! in and changes nothing; otherwise someone not signed in is sent to sign in and back,
//! someone signed in without a way in is refused, and every answer stays private.
const std = @import("std");
const http = @import("../../lib/http.zig");
const registry = @import("../../server/registry.zig");
const identity_module = @import("../rest/identity.zig");
const access_operations = @import("../../operations/access.zig");
const model = @import("../../model.zig");
const Project = @import("../../server/project.zig").Project;

const Request = http.Request;
const Response = http.Response;

pub const Door = enum {
    /// Everyone may enter: answer as usual.
    open,
    /// This visitor may enter; the answer is theirs alone.
    private,
    /// The door answered: sent to sign in, or refused.
    answered,
};

pub fn door(
    project: *const Project,
    arena: std.mem.Allocator,
    request: *const Request,
    response: *Response,
) !Door {
    std.debug.assert(request.path().len > 0);
    std.debug.assert(project.connection.transaction_depth == 0);

    var system = identity_module.context(project, arena, .system);
    // What the site's access is, or no answer at all: never open because it did not read.
    const site = try access_operations.site_of(&system);

    if (site.mode == .open) {
        return .open;
    }

    try keep_private(response);

    const caller = try @import("delivery.zig").visitor_of(project, arena, request);

    if (caller.user_id() == null) {
        // The admin's sign-in, on its own host when it has one: back on the same address
        // there, the admin sends staff on to the site with a staff pass.
        const origin = if (project.split()) project.admin_origin else "";
        const location = try std.fmt.allocPrint(arena, "{s}{s}/admin/login?return={s}", .{
            origin,
            project.admin_path(),
            try @import("../admin.zig").query_value(arena, request.path()),
        });

        try response.redirect(.see_other, location);

        return .answered;
    }

    if (try may_enter(project, arena, caller, site)) {
        return .private;
    }

    try response.set_body(
        .forbidden,
        "text/plain; charset=utf-8",
        "This site is not open to your account yet.",
    );

    return .answered;
}

fn may_enter(
    project: *const Project,
    arena: std.mem.Allocator,
    caller: @import("../../sdk.zig").Caller,
    site: model.access.Site,
) !bool {
    std.debug.assert(site.mode != .open);
    std.debug.assert(caller.user_id() != null);

    if (site.mode == .signed_in) {
        return true;
    }

    var ctx = identity_module.context(project, arena, caller);

    if (registry.SDK.reaches_admin(&ctx)) {
        return true;
    }

    if (site.mode == .staff) {
        return false;
    }

    for (caller.roles() orelse &.{}) |held| {
        for (site.roles) |let_in| {
            if (std.mem.eql(u8, held, let_in)) {
                return true;
            }
        }
    }

    return false;
}

/// Kept by no cache shared with anyone else, the edge's included, and varying by who asks.
pub fn keep_private(response: *Response) !void {
    std.debug.assert(response.headers_len <= 64);

    try response.set_header("Cache-Control", "private, no-store");
    try response.set_header("CDN-Cache-Control", "no-store");
    try response.set_header("Vary", "Cookie");
}
