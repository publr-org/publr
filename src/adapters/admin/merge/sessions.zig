//! Settings › AI › Agent sessions: every building session, from every tool, the newest
//! first (`build/sessions.zig`), as Build shows its newest: each branch open for review, the
//! branches merged since, and the person's conversations here; each opens its review or its
//! conversation. The AI page's first tab where branches are kept.
const std = @import("std");
const admin = @import("../../admin.zig");
const frame_pages = @import("../frame/pages.zig");
const sessions = @import("../build/sessions.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Page = admin.views.MergeSessions;
const Item = Page.SessionsItem;

pub const path = frame_pages.ai_sessions_address;

/// The most sessions the page lists.
const listed_max: u32 = 200;

/// Draws Settings › AI › Agent sessions: every session, the most recently changed first.
pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const found = try sessions.list(&session);

    try admin.screen(&session, .ok, Page, .{
        .tabs = try frame_pages.tabs_lit(Page.TabsItem, &session, frame_pages.ai, .lead),
        .sessions = try sessions.as(Item, &session, found, listed_max),
    }, .{});
}
