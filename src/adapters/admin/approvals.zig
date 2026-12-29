//! The page an outside agent opens in its person's browser when plugins it installed ask for
//! what it may not grant itself: what each plugin needs, allowed or not at once, as the person
//! (`operations/approval.zig`), and nothing else on the page. What was decided goes to the
//! activity log; a grant is revoked on its plugin's page.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const approval = @import("../../operations/approval.zig");
const branch = @import("../../operations/branch.zig");
const store = @import("../../store.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/approvals";
/// Where a failure leads: Build, where agents work.
const leave = "/admin/build";
pub const routes_count: u32 = 2;
/// Requests one approval holds, at most.
const items_max: u32 = store.approvals.items_max;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back ++ "/:id", &review);
    router.post(back ++ "/:id/decide", &decide);
}

/// `GET /admin/approvals/:id`: the approval to decide, or as it was decided. With `env`, it
/// waits in that branch: the person is taken there, signed in, to decide it.
pub fn review(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const id = try admin.param(&session, "id", leave) orelse return;
    const env = admin.query_param(&session, "env") orelse "";

    if (env.len > 0) {
        return into_branch(&session, response, ctx, env, id);
    }

    const got = registry.SDK.dispatch(&session.ctx, approval.Get, .{
        .id = id,
    }) catch |err| {
        return admin.fail(&session, err, leave);
    };
    const arena = session.arena;

    try admin.screen(&session, .ok, views.Approval, .{
        .agent = if (got.approval.device.len > 0) got.approval.device else "Your agent",
        .state = got.approval.state,
        .decide_action = try std.fmt.allocPrint(arena, "{s}/{s}/decide", .{ back, id }),
        .plugins = try plugins_of(arena, got.items),
        .approval_id = id,
        .count = @floatFromInt(waiting_count(got.items)),
    }, .{});
}

/// The branch the approval waits in, opened signed in at the approval.
fn into_branch(
    session: *admin.Session,
    response: *Response,
    ctx: *Context,
    env: []const u8,
    id: []const u8,
) Error!void {
    std.debug.assert(env.len > 0);
    std.debug.assert(id.len > 0);

    const path = try std.fmt.allocPrint(session.arena, "{s}/{s}", .{ back, id });
    const moved = registry.SDK.dispatch(&session.ctx, branch.Switch, .{
        .name = env,
        .path = path,
    }) catch |err| {
        if (try admin.waits_for_copy(session, ctx, err)) {
            return;
        }

        return admin.fail(session, err, leave);
    };

    try response.redirect(.see_other, moved.url);
}

/// `POST /admin/approvals/:id/decide`: the plugins the person allowed, one by one (`allowed`,
/// their names comma-separated; empty: none), the others refused; the agent hears at once.
pub fn decide(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, leave) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", leave) orelse return;
    const said = post.form.get("allowed") orelse "";
    var allowed: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, said, ',');

    while (names.next()) |name| {
        if (name.len > 0 and allowed.items.len < items_max) {
            allowed.append(session.arena, name) catch return error.OutOfMemory;
        }
    }

    if (allowed.items.len > 0) {
        _ = registry.SDK.dispatch(&session.ctx, approval.Approve, .{
            .id = id,
            .plugins = allowed.items,
        }) catch |err| return admin.fail(session, err, leave);
    } else {
        _ = registry.SDK.dispatch(&session.ctx, approval.Refuse, .{
            .id = id,
        }) catch |err| return admin.fail(session, err, leave);
    }

    // The agent waiting on it hears now, before this answers: then the page may close.
    @import("../../server/mcp_approve.zig").answer_now(session.project, session.arena);

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        id,
    }));
}

fn waiting_count(items: []const approval.Item) u32 {
    std.debug.assert(items.len <= items_max);

    var count: u32 = 0;

    for (items) |item| {
        if (std.mem.eql(u8, item.state, "waiting")) {
            count += 1;
        }
    }

    return count;
}

const Plugin = views.Approval.PluginsItem;
const Ask = @typeInfo(@FieldType(Plugin, "asks")).pointer.child;

/// The requests grouped by plugin, in the order they were asked.
fn plugins_of(arena: std.mem.Allocator, items: []const approval.Item) Error![]const Plugin {
    std.debug.assert(items.len <= items_max);

    var plugins: std.ArrayList(Plugin) = .empty;

    for (items) |item| {
        const at = for (plugins.items, 0..) |plugin, index| {
            if (std.mem.eql(u8, plugin.name, item.plugin)) {
                break index;
            }
        } else plugins.items.len;

        if (at == plugins.items.len) {
            plugins.append(arena, .{
                .name = item.plugin,
                .asks = &.{},
            }) catch return error.OutOfMemory;
        }

        const asks = plugins.items[at].asks;
        const grown = std.mem.concat(arena, Ask, &.{ asks, &.{.{
            .sentence = item.sentence,
            .key = item.key,
            .reason = item.reason,
            .reaches = item.reaches,
        }} }) catch return error.OutOfMemory;

        plugins.items[at].asks = grown;
    }

    return plugins.items;
}

/// A person's name as the admin shows it: "you" for the signed-in one.
pub fn person_of(session: *admin.Session, user_id: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (user_id.len == 0) {
        return "someone";
    }

    if (session.ctx.caller.user_id()) |own| {
        if (std.mem.eql(u8, own, user_id)) {
            return "you";
        }
    }

    const account = try account_of(session, user_id) orelse return "someone";

    if (account.user.display_name.len > 0) {
        return account.user.display_name;
    }

    return account.user.email;
}

/// The account named, for its name; null when it cannot be read.
fn account_of(session: *admin.Session, user_id: []const u8) Error!?store.users.Credentials {
    std.debug.assert(user_id.len > 0);

    const db = session.ctx.db;

    // Dropped error: best-effort wording, a name for a line of text; memory stays an error.
    return store.users.find_by_id(db, session.arena, user_id) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}
