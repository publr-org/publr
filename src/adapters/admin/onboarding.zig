//! Set up (`/admin/plugin-setup`): the onboarding steps of plugins just enabled, one at a
//! time, each the plugin's own settings form by declaration with what its `.setup` asks
//! over it (`operations/plugin/onboarding.zig` keeps what waits). It opens by itself on the
//! admin's main pages while steps no one has seen or skipped wait; Skip setup closes it and
//! leaves a notification leading back to the steps not answered. A person sees only the
//! steps whose form they may open.
const std = @import("std");
const admin = @import("../admin.zig");
const model = @import("../../model.zig");
const onboarding = @import("../../operations/plugin/onboarding.zig");
const labels = @import("../../operations/plugin/labels.zig");
const pages = @import("frame/pages.zig");
const form = @import("frame/form.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
/// What the steps' reads and writes may fail with besides the admin's own.
const Failed = Error || @import("../../sdk.zig").Error;
const Session = admin.Session;
const View = admin.views.PluginSetup;

pub const path = onboarding.path;
pub const routes_count: u32 = 3;

/// Where the flow ends when nothing else was asked for.
const back_default = "/admin/content";

/// The pages the flow opens from by itself: where people land and the main sections, never
/// a page in the middle of something (a review, a device's approval, a step's own page).
const opens_from = [_][]const u8{
    "/admin/content",
    "/admin/media",
    "/admin/structure",
    "/admin/settings",
    "/admin/settings/system",
    "/admin/settings/plugins",
};

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(path, &show);
    router.post(path ++ "/answered", &answered);
    router.post(path ++ "/skip", &skip);
}

/// A waiting step the person may answer, with its form page.
const Shown = struct {
    step: onboarding.Step,
    page: pages.Page,
};

/// The steps the flow shows the person: those not seen yet when any wait (the plugins just
/// enabled), else every one waiting (opened again from the notification).
fn shown_of(session: *const Session) Failed![]const Shown {
    std.debug.assert(session.signed_in());

    const steps = try onboarding.waiting(session.ctx.db, session.arena);
    const all = try pages.all(session);
    var fresh: std.ArrayList(Shown) = .empty;
    var every: std.ArrayList(Shown) = .empty;

    for (steps) |step| {
        const page = for (all) |one| {
            const same = std.mem.eql(u8, one.plugin, step.plugin) and
                std.mem.eql(u8, one.path, step.page);

            if (same and one.declared() and one.setup.len > 0) {
                break one;
            }
        } else continue;
        const item: Shown = .{
            .step = step,
            .page = page,
        };

        try every.append(session.arena, item);

        if (step.fresh) {
            try fresh.append(session.arena, item);
        }
    }

    return if (fresh.items.len > 0) fresh.items else every.items;
}

/// Called by `admin.screen` before a page is drawn: on one of the main pages, while steps
/// no one has seen wait for this person, the flow opens instead. True once redirected. A
/// step that cannot be read never stands in the way of the page asked for.
pub fn opened(session: *const Session) Error!bool {
    std.debug.assert(session.response.body.len == 0);

    // Dropped error: the flow is optional; when its steps cannot be read the page asked
    // for opens as it is. Memory and the response's own failures still return.
    return opening(session) catch |err| switch (err) {
        error.OutOfMemory,
        error.WriteFailed,
        error.BodyTooLarge,
        error.HeaderTooLarge,
        error.InvalidHeader,
        error.TooManyHeaders,
        => |kept| kept,
        else => false,
    };
}

fn opening(session: *const Session) Failed!bool {
    std.debug.assert(session.ctx.now_ms > 0);

    const request = session.request;

    if (request.method() != .get or !session.signed_in()) {
        return false;
    }

    const here = request.path();
    const main_page = for (opens_from) |one| {
        if (std.mem.eql(u8, one, here)) {
            break true;
        }
    } else false;

    if (!main_page or !try onboarding.opens(session.ctx.db, session.arena)) {
        return false;
    }

    for (try shown_of(session)) |shown| {
        if (shown.step.fresh) {
            const to = try std.fmt.allocPrint(session.arena, "{s}?back={s}", .{ path, here });

            try session.response.redirect(.see_other, to);

            return true;
        }
    }

    return false;
}

fn back_of(asked: ?[]const u8) []const u8 {
    std.debug.assert(back_default.len > 0 and back_default[0] == '/');

    const back = asked orelse return back_default;
    const in_admin = std.mem.startsWith(u8, back, "/admin/") and
        !std.mem.startsWith(u8, back, path);
    const plain = std.mem.indexOfAny(u8, back, "\r\n\\") == null;

    return if (in_admin and plain and back.len <= 500) back else back_default;
}

fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const back = back_of(admin.query_param(&session, "back"));
    const done_text = admin.query_param(&session, "done") orelse "0";
    // Dropped error: `done` only counts the steps answered, for "2 of 3"; an address whose
    // count is not a number counts from the first.
    const done = std.fmt.parseInt(u32, done_text, 10) catch 0;
    const shown = shown_of(&session) catch |err| return failed(&session, err, back);

    if (shown.len == 0) {
        return response.redirect(.see_other, back);
    }

    const first = shown[0];
    const page = first.page;
    const fields = try form.fields_of(&session, page, View.FieldsItem) orelse return;
    const summary = labels.summary_of(&session.ctx, page.plugin);
    const named = model.plugin_label.of(page.plugin, summary);
    const plugin = try session.declared_by(page.plugin, named);

    try admin.screen(&session, .ok, View, .{
        .plugin = plugin,
        .at = done + 1,
        .of = done + @as(u32, @intCast(shown.len)),
        .question = try session.declared_by(page.plugin, page.setup),
        .operation = page.save,
        .preview = page.preview,
        .fields = fields,
        .place = try place_of(&session, page),
        .place_href = try page.href(session.arena),
        .step_plugin = page.plugin,
        .step_page = page.path,
        .done = done,
        .back = back,
        .done_action = path ++ "/answered",
        .skip_action = path ++ "/skip",
    }, .{
        .settings_path = try page.href(session.arena),
    });
}

/// Where the step's option lives for good, as the menu names it: `Settings › Currency` for a
/// tab, the page's own label otherwise.
fn place_of(session: *Session, page: pages.Page) Error![]const u8 {
    std.debug.assert(page.declared());

    const label = try session.declared_by(page.plugin, page.label);
    const all = try pages.all(session);
    const parent = pages.parent_of(all, page) orelse return label;
    const Tab = admin.views.PluginFormPage.TabsItem;
    const header = try pages.header_of(Tab, session, all, page, parent);

    return std.fmt.allocPrint(session.arena, "{s} › {s}", .{ header.title, label });
}

/// The step's form was saved: it waits no more, and the next step opens.
fn answered(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, path) orelse return;
    const session = &post.session;
    const plugin = post.form.text("plugin") orelse "";
    const page_path = post.form.text("page") orelse "";
    // Dropped error: as on the page, a count that is not a number counts from the first.
    const done = std.fmt.parseInt(u32, post.form.text("done") orelse "0", 10) catch 0;
    const back = back_of(post.form.text("back"));

    const shown = shown_of(session) catch |err| return failed(session, err, back);
    const mine = for (shown) |one| {
        const same = std.mem.eql(u8, one.page.plugin, plugin) and
            std.mem.eql(u8, one.page.path, page_path);

        if (same) {
            break true;
        }
    } else false;

    if (mine) {
        written(session, plugin, page_path, null) catch |err| return failed(session, err, back);
    }

    const next = try std.fmt.allocPrint(session.arena, "{s}?done={d}&back={s}", .{
        path,
        done,
        back,
    });

    return session.response.redirect(.see_other, next);
}

/// Skip setup: the flow closes, its steps still wait, and the bell leads back to them.
fn skip(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, path) orelse return;
    const session = &post.session;
    const back = back_of(post.form.text("back"));
    const shown = shown_of(session) catch |err| return failed(session, err, back);
    const person = session.ctx.caller.user_id() orelse "";

    if (shown.len > 0 and person.len > 0) {
        const title = try session.translated("Finish setting up your plugins", .{});
        const text = try session.translated_count(
            "{count} step is waiting. Every step is optional, and also on its " ++
                "plugin's settings page.",
            "{count} steps are waiting. Every step is optional, and also on its " ++
                "plugin's settings page.",
            shown.len,
        );

        written(session, "", "", .{
            .person = person,
            .title = title,
            .text = text,
        }) catch |err| return failed(session, err, back);
    }

    return session.response.redirect(.see_other, back);
}

/// One write in its own transaction: the step answered, or with `notice`, the flow skipped.
fn written(
    session: *Session,
    plugin: []const u8,
    page: []const u8,
    notice: ?onboarding.Notice,
) Failed!void {
    var transaction = try session.ctx.db.transaction();
    errdefer transaction.rollback();

    if (notice) |told| {
        try onboarding.skip(&session.ctx, told);
    } else {
        try onboarding.answered(&session.ctx, plugin, page);
    }

    try transaction.commit();
}

/// The admin's own failures as they are; a step's read or write that failed, said on a page.
fn failed(session: *Session, err: Failed, back: []const u8) Error!void {
    std.debug.assert(back.len > 0);

    return switch (err) {
        error.OutOfMemory,
        error.WriteFailed,
        error.BodyTooLarge,
        error.HeaderTooLarge,
        error.InvalidHeader,
        error.TooManyHeaders,
        => |kept| kept,
        else => admin.fail(session, err, back),
    };
}
