//! Settings › AI › Agent sessions: every branch open for review, the most recently reviewed
//! first, with who started it, when it was last reviewed, and the verdict said last; each
//! opens its review, which runs in the branch. A branch keeps its own verdicts, so each
//! one's are read from its database. The AI page's first tab where branches are kept.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const publr = @import("../../../publr/root.zig");
const branch = @import("../../../operations/branch.zig");
const review_status = @import("../../../server/merge/review_status.zig");
const state_module = @import("../../../server/merge/state.zig");
const frame_pages = @import("../frame/pages.zig");
const HostApi = @import("../../../sdk/plugin/context.zig").HostApi;

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const Page = admin.views.MergeSessions;
const Item = Page.SessionsItem;

pub const path = frame_pages.ai_sessions_address;

/// Draws Settings › AI › Agent sessions: every branch open for review, the most recently
/// changed first.
pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, branch.List, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    var api: HostApi = .{
        .inner = &session.ctx,
    };
    var items: std.ArrayList(Item) = .empty;

    std.debug.assert(listed.copies.len > 0);

    for (listed.copies) |entry| {
        if (entry.kind != .branch) {
            continue;
        }

        try items.append(session.arena, try item_of(api.ctx(), entry));
    }

    std.mem.sort(Item, items.items, {}, newer);

    try admin.screen(&session, .ok, Page, .{
        .tabs = try frame_pages.tabs_lit(Page.TabsItem, &session, frame_pages.ai, .lead),
        .sessions = items.items,
    }, .{});
}

fn item_of(ctx: *publr.Ctx, entry: branch.Entry) Error!Item {
    std.debug.assert(entry.name.len > 0);

    const said = try standing(ctx, entry.name);
    const changed_ms = @max(said.at, entry.created_at_ms);
    const times = publr.Host.admin_pages;

    return .{
        .title = entry.title,
        .made_by = entry.made_by,
        .started = times.time_text(ctx.arena(), entry.created_at_ms),
        .changed = times.time_text(ctx.arena(), changed_ms),
        .changed_ms = @floatFromInt(changed_ms),
        .status = said.status,
        .href = try std.fmt.allocPrint(ctx.arena(), branch.review_path, .{entry.name}),
    };
}

const Standing = struct {
    /// The verdict said last; empty for none.
    status: []const u8,
    /// Milliseconds, as the reviews table keeps them; 0 for no review
    at: i64,
};

/// The verdict said last on the branch and when anything was last said there, read from its
/// own database. Whether the branch changed since is the review's to tell, in the branch: a
/// copy's activity log is read only by the copy itself.
fn standing(ctx: *publr.Ctx, name: []const u8) Error!Standing {
    std.debug.assert(name.len > 0);

    const none: Standing = .{
        .status = "",
        .at = 0,
    };
    const state = state_module.of(ctx) orelse return none;
    const there = ctx.call(branch.Locate, .{
        .name = name,
    }) catch return none;
    const arena = ctx.arena();
    const db_path = try arena.dupeSentinel(u8, there.db_path, 0);
    const connection = state.databases.open(arena, db_path) catch return none;
    defer connection.close(arena);

    const row = review_status.of(connection, arena, name) catch return none;
    const said = review_status.list(connection, arena, name) catch return none;

    return .{
        .status = if (row) |found| found.status else "",
        .at = if (said.len > 0) said[said.len - 1].at else 0,
    };
}

fn newer(_: void, left: Item, right: Item) bool {
    std.debug.assert(left.changed_ms >= 0);

    return left.changed_ms > right.changed_ms;
}
