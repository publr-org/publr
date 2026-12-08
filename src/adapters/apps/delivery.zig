//! The public site's door: before a page, a not-found page or an island goes out, the
//! plugins' delivery gates (`sdk.delivery`) say whether this visitor gets it, gets it
//! privately, or gets the gate's own answer instead. With no gates, nothing is asked and
//! nothing changes.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const http = @import("../../lib/http.zig");
const identity_module = @import("../rest/identity.zig");
const split = @import("../../server/split.zig");
const Project = @import("../../server/project.zig").Project;

const Request = http.Request;
const Response = http.Response;

pub const Door = enum {
    /// Deliver as usual.
    open,
    /// Deliver, kept out of shared caches.
    private,
    /// A gate answered; the response is written.
    refused,
};

pub fn door(
    project: *const Project,
    arena: std.mem.Allocator,
    request: *const Request,
    response: *Response,
) !Door {
    std.debug.assert(request.path().len > 0);
    std.debug.assert(project.delivery_gates.len <= sdk.delivery.gates_max);

    if (project.delivery_gates.len == 0) {
        return .open;
    }

    var ctx = identity_module.context(project, arena, .system);
    var system: @import("../../sdk/plugin/context.zig").HostApi = .{
        .inner = &ctx,
    };
    const visitor = try visitor_of(project, arena, request);
    const delivery: sdk.delivery.Delivery = .{
        .ctx = system.ctx(),
        .visitor = @import("../../sdk/plugin/caller_view.zig").view_of(visitor, .{
            .from = .app,
        }),
        .path = request.path(),
        .header_of = header_of,
        .source = request,
    };

    switch (try sdk.delivery.decide(project.delivery_gates, &delivery)) {
        .open => return .open,
        .private => {
            try keep_private(response);
            return .private;
        },
        .refuse => |refusal| {
            const status = std.enums.fromInt(http.Status, refusal.status) orelse .forbidden;

            try keep_private(response);
            try response.set_body(status, "text/html; charset=utf-8", refusal.body);
            return .refused;
        },
    }
}

/// Who asks: signed in on this host, else, on the site's host of a split project, the
/// administrator the admin sent here with a staff pass.
pub fn visitor_of(
    project: *const Project,
    arena: std.mem.Allocator,
    request: *const Request,
) identity_module.IdentifyError!sdk.Caller {
    std.debug.assert(request.path().len > 0);

    const signed_in = (try identity_module.identify_on_site(request, arena, project)).caller;

    if (signed_in.user_id() != null or !project.split() or project.on_admin_host(request)) {
        return signed_in;
    }

    const staff = (try split.staff_identity(project, arena, request)).caller;

    std.debug.assert(staff == .anonymous or staff.user_id() != null);

    return staff;
}

fn header_of(source: *const anyopaque, name: []const u8) ?[]const u8 {
    const request: *const Request = @ptrCast(@alignCast(source));

    std.debug.assert(name.len > 0);

    return request.header(name);
}

/// For an answer a gate made personal: whatever the render set, no shared cache keeps it.
pub fn keep_private(response: *Response) !void {
    std.debug.assert(response.headers_len <= response.headers.len);

    try response.set_header("Cache-Control", "private, no-store");
    // A CDN reads its own header first: it must not keep this one either.
    try response.set_header("CDN-Cache-Control", "no-store");
    try response.set_header("Vary", "Cookie");
}
