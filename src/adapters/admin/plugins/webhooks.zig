//! A plugin's Webhooks tab: each webhook in a row (its address, whether its key is set, its
//! last delivery), and each webhook's page: Setup (the address and the key both sides share)
//! and Deliveries (what was sent, newest first, each whose signature held with Run again).

const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const activity_page = @import("../activity.zig");
const definitions = @import("../definitions.zig");
const plugin_operations = @import("../../../operations/plugin.zig");
const webhook = @import("../../../operations/webhook.zig");

const views = admin.views;
const back = "/admin/settings/plugins";

/// Whether the plugin declares a webhook: its page then has the tab.
pub fn has_webhooks(session: *admin.Session, plugin: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    for (registry.webhook_owners) |owner| {
        if (std.mem.eql(u8, owner, plugin)) {
            return true;
        }
    }

    const sandboxed = session.ctx.sandboxed_plugins orelse return false;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, plugin)) {
            return manifest.webhooks.len > 0;
        }
    }

    return false;
}

pub const routes_count: u32 = 2;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back ++ "/:name/webhooks/:hook", &setup);
    router.get(back ++ "/:name/webhooks/:hook/logs", &deliveries_tab);
}

/// The plugin's webhooks and what was sent to them; null when the failure page answered.
const Read = struct {
    detail: plugin_operations.Detail,
    listed: webhook.List.Out,
};

fn read(session: *admin.Session, name: []const u8) admin.Error!?Read {
    std.debug.assert(name.len > 0);

    const detail = try @import("head.zig").detail_of(session, name) orelse return null;
    const listed = registry.SDK.dispatch(&session.ctx, webhook.List, .{
        .plugin = name,
    }) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };

    return .{
        .detail = detail,
        .listed = listed,
    };
}

/// `GET /:name/webhooks`: each webhook in a row.
pub fn show(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const found = try read(&session, name) orelse return;
    const arena = session.arena;
    const site = try definitions.host_url_of(&session);
    const Page = views.PluginWebhooks;
    const rows = try arena.alloc(Page.WebhooksItem, found.listed.webhooks.len);
    const plugin_head = @import("head.zig");

    for (found.listed.webhooks, rows) |item, *row| {
        const key = key_of(found.detail.secrets, item.secret);
        var last_at: []const u8 = "";
        var last_result: []const u8 = "";

        // Deliveries come newest first: the first of this webhook's is its last.
        for (found.listed.deliveries) |delivery| {
            if (std.mem.eql(u8, delivery.name, item.name)) {
                const at = session.local_ms(delivery.received_at);
                const when = try activity_page.when_of(arena, at);

                last_at = try std.fmt.allocPrint(arena, "{s} {s}", .{ when.date, when.time });
                last_result = delivery.result;
                break;
            }
        }

        row.* = .{
            .name = item.name,
            .href = try plugin_head.href(&session, name, try std.fmt.allocPrint(
                arena,
                "/webhooks/{s}",
                .{item.name},
            )),
            .url = try std.fmt.allocPrint(arena, "{s}{s}", .{ site, item.path }),
            .secret = item.secret,
            .secret_set = if (key) |one| one.set else false,
            .last_at = last_at,
            .last_result = last_result,
        };
    }

    try admin.screen(&session, .ok, Page, .{
        .head = try plugin_head.of(Page.Head, &session, found.detail, .webhooks),
        .kept = try plugin_head.kept_of([]Page.KeptItem, &session, name),
        .webhooks = rows,
    }, .{});
}

fn setup(request: *admin.Request, response: *admin.Response, ctx: *admin.Context) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const saved = admin.query_param(&session, "saved") != null;
    const notice = if (saved) try session.translated("Saved.", .{}) else "";

    try hook_screen(&session, request.param("hook") orelse "", .setup, notice, "");
}

fn deliveries_tab(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const done = admin.query_param(&session, "done") orelse "";
    const notice = if (std.mem.eql(u8, done, "again"))
        try session.translated("Queued to run again now.", .{})
    else
        "";

    try hook_screen(&session, request.param("hook") orelse "", .deliveries, notice, "");
}

const HookTab = enum { setup, deliveries };

/// The page of the plugin's webhook named `hook`, on `tab`.
fn hook_screen(
    session: *admin.Session,
    hook: []const u8,
    tab: HookTab,
    notice: []const u8,
    problem: []const u8,
) admin.Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(notice.len == 0 or problem.len == 0);

    const name = try admin.param(session, "name", back) orelse return;
    const found = try read(session, name) orelse return;
    const arena = session.arena;
    const Page = views.PluginWebhook;
    const item = for (found.listed.webhooks) |one| {
        if (std.mem.eql(u8, one.name, hook)) {
            break one;
        }
    } else return admin.fail(session, error.NotFound, back);
    const key = key_of(found.detail.secrets, item.secret);
    const own = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, name });
    const here = try std.fmt.allocPrint(arena, "{s}/webhooks/{s}", .{ own, item.name });
    var shown: std.ArrayList(Page.DeliveriesItem) = .empty;

    for (found.listed.deliveries) |delivery| {
        if (!std.mem.eql(u8, delivery.name, item.name)) {
            continue;
        }

        const when = try activity_page.when_of(arena, session.local_ms(delivery.received_at));

        try shown.append(arena, .{
            .date = when.date,
            .time = when.time,
            .sender = delivery.sender,
            .result = delivery.result,
            .problem = delivery.problem,
            .lines = delivery.lines,
            .run_action = if (delivery.verified)
                try std.fmt.allocPrint(arena, "{s}/webhooks/{d}/run", .{ own, delivery.id })
            else
                "",
        });
    }

    try admin.screen(session, .ok, Page, .{
        .name = item.name,
        .plugin = name,
        .plugins_href = if (found.detail.mode == .native) back ++ "/built-in" else back,
        .plugin_href = own,
        .list_href = try std.fmt.allocPrint(arena, "{s}/webhooks", .{own}),
        .tab = @tagName(tab),
        .setup_href = here,
        .deliveries_href = try std.fmt.allocPrint(arena, "{s}/logs", .{here}),
        .url = try std.fmt.allocPrint(arena, "{s}{s}", .{
            try definitions.host_url_of(session),
            item.path,
        }),
        .secret = item.secret,
        .secret_label = if (key) |one| one.label else item.secret,
        .secret_help = if (key) |one| one.help else "",
        .secret_set = if (key) |one| one.set else false,
        .action = try std.fmt.allocPrint(arena, "{s}/secrets", .{own}),
        .deliveries = shown.items,
        .notice = notice,
        .problem = problem,
    }, .{});
}

/// Run again: a delivery whose signature held queued to run once more, then back to its
/// webhook's Deliveries.
pub fn run_again(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const id_text = try admin.param(session, "id", back) orelse return;
    const hook = post.form.text("hook") orelse "";

    _ = registry.SDK.dispatch(&session.ctx, webhook.RunAgain, .{
        .delivery = std.fmt.parseInt(i64, id_text, 10) catch 0,
    }) catch |err| {
        const failure = if (err == error.Failed) session.ctx.failure else null;
        const said = if (failure) |found| found.message else @errorName(err);

        return hook_screen(session, hook, .deliveries, "", said);
    };

    const location = if (hook.len > 0 and valid_name(hook))
        try std.fmt.allocPrint(session.arena, "{s}/{s}/webhooks/{s}/logs?done=again", .{
            back,
            name,
            hook,
        })
    else
        try std.fmt.allocPrint(session.arena, "{s}/{s}/webhooks", .{ back, name });

    try response.redirect(.see_other, location);
}

/// A webhook's name as declared: lowercase letters, digits and `_`, so it is safe in a path.
pub fn valid_name(name: []const u8) bool {
    std.debug.assert(name.len <= 4096);

    if (name.len == 0 or name.len > 64) {
        return false;
    }

    for (name) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return false;
        }
    }

    return true;
}

/// The declared secret named `name`; null when the plugin declares none by that name.
fn key_of(
    secrets: []const plugin_operations.Detail.Secret,
    name: []const u8,
) ?plugin_operations.Detail.Secret {
    std.debug.assert(secrets.len <= 32);

    for (secrets) |secret| {
        if (name.len > 0 and std.mem.eql(u8, secret.name, name)) {
            return secret;
        }
    }

    return null;
}
