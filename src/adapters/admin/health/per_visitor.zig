//! Settings › Site Health › Drawn per visitor: pages that would be built files but read
//! content open to some readers only, so every request draws them.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const per_visitor = @import("../../../operations/health/per_visitor.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const back = "/admin/health";

const Shown = views.HealthPerVisitor.PagesItem;

/// The first page of them; the CLI lists the rest.
pub fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, per_visitor.PerVisitor, .{}) catch |err| {
        return admin.fail(&session, err, back);
    };
    const shown = try session.arena.alloc(Shown, listed.pages.len);

    for (listed.pages, shown) |found, *item| {
        const app = session.project.find(found.app);

        item.* = .{
            .app = if (app) |known| known.spec.label else found.app,
            .path = found.path,
            .href = if (app) |known|
                try std.mem.concat(session.arena, u8, &.{ known.url, found.path })
            else
                "",
            .lists = try std.mem.join(session.arena, ", ", found.lists),
        };
    }

    try admin.screen(&session, .ok, views.HealthPerVisitor, .{
        .pages = shown,
        .more = listed.next.len > 0,
    }, .{});
}
