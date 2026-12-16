//! Set up (`/admin/plugin-setup`): the onboarding steps of plugins just enabled, full screen
//! with none of the admin around it (`ui/pages/PluginSetup.ptsx` draws every screen in the
//! browser: a welcome, one step at a time, All set). Each step is its plugin's declaration
//! (`publr.plugin.Step`, carried by its manifest): its question and the fields of its save,
//! drawn from the `.form` page that saves through the same operation, so they are filled as
//! that page fills them. Picking an answer saves it at once through the plugin's own save;
//! the flow ends with one post saying which steps were answered
//! (`operations/plugin/onboarding.zig` keeps what waits).
//!
//! It opens by itself on the admin's main pages and on a branch's review while steps no one
//! has seen wait and their work is done. A person sees only the steps whose form they may
//! open.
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
/// What the steps' reads may fail with besides the admin's own.
const Failed = Error || @import("../../sdk.zig").Error;
const Session = admin.Session;
const View = admin.views.PluginSetup;
const StepItem = View.StepsItem;
const FieldItem = @typeInfo(@FieldType(StepItem, "fields")).pointer.child;
const PageField = admin.views.PluginFormPage.FieldsItem;
const ManifestStep = model.sandboxed_plugin.Step;

pub const path = onboarding.path;
pub const routes_count: u32 = 2;

/// Where the flow ends when nothing else was asked for.
const back_default = "/admin/content";

/// The pages the flow opens from by itself: where people land and the main sections, never
/// a page in the middle of something; and a branch's review, which a session's finish opens.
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
    router.post(path ++ "/closed", &closed);
}

/// A waiting step the person may answer: its declaration and the form page it saves
/// through.
const Shown = struct {
    step: onboarding.Step,
    declared: ManifestStep,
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
        const declared = declared_of(session, step) orelse continue;
        const page = page_of(all, step.plugin, declared.save) orelse continue;
        const item: Shown = .{
            .step = step,
            .declared = declared,
            .page = page,
        };

        try every.append(session.arena, item);

        if (step.fresh) {
            try fresh.append(session.arena, item);
        }
    }

    return if (fresh.items.len > 0) fresh.items else every.items;
}

/// The step as its plugin's manifest declares it; null once the plugin is gone or no longer
/// declares it.
fn declared_of(session: *const Session, step: onboarding.Step) ?ManifestStep {
    std.debug.assert(step.at > 0);

    const sandboxed = session.ctx.sandboxed_plugins orelse return null;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, step.plugin)) {
            const listed = manifest.onboarding;

            return if (step.at <= listed.len) listed[step.at - 1] else null;
        }
    }

    return null;
}

/// The plugin's form page saving through `save`, if the person may open it.
fn page_of(all: []const pages.Page, plugin: []const u8, save: []const u8) ?pages.Page {
    std.debug.assert(save.len > 0);

    for (all) |one| {
        if (one.declared() and std.mem.eql(u8, one.plugin, plugin) and
            std.mem.eql(u8, one.save, save))
        {
            return one;
        }
    }

    return null;
}

/// Called by `admin.screen` before a page is drawn: on one of the main pages or a branch's
/// review, while steps no one has seen wait for this person and their work is done, the
/// flow opens instead. True once redirected. A step that cannot be read never stands in the
/// way of the page asked for.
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
    const review = std.mem.startsWith(u8, here, "/admin/merge/") and
        std.mem.endsWith(u8, here, "/approve");
    const main_page = for (opens_from) |one| {
        if (std.mem.eql(u8, one, here)) {
            break true;
        }
    } else review;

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
    const shown = shown_of(&session) catch |err| return failed(&session, err, back);

    if (shown.len == 0) {
        return response.redirect(.see_other, back);
    }

    const steps = try session.arena.alloc(StepItem, shown.len);

    for (steps, 0..) |*step, index| {
        step.* = try step_of(&session, shown, @intCast(index)) orelse return;
    }

    try admin.screen(&session, .ok, View, .{
        .plugins = try plugins_of(&session, steps),
        .steps = steps,
        .back = back,
        .closed_action = path ++ "/closed",
    }, .{});
}

/// One step as the view draws it: its plugin, where it is among the plugin's steps, its
/// question and its fields filled; null once a failure is shown.
fn step_of(session: *Session, shown: []const Shown, index: u32) Error!?StepItem {
    std.debug.assert(index < shown.len);

    const one = shown[index];
    var page = one.page;

    page.read = one.declared.read;

    const all_fields = try form.fields_of(session, page, PageField) orelse return null;
    var at: u32 = 0;
    var of: u32 = 0;

    for (shown, 0..) |other, place| {
        if (std.mem.eql(u8, other.step.plugin, one.step.plugin)) {
            of += 1;
            at += @intFromBool(place <= index);
        }
    }

    return .{
        .key = try onboarding.name_of(session.arena, one.step),
        .plugin = one.step.plugin,
        .plugin_label = try label_of(session, one.step.plugin),
        .at = at,
        .of = of,
        .title = try session.declared_by(one.step.plugin, one.declared.title),
        .description = try session.declared_by(one.step.plugin, one.declared.description),
        .save = one.declared.save,
        .fields = try asked_of(session.arena, all_fields, one.declared.fields),
    };
}

/// The save's fields as the flow takes them, those the step asks (`fields`, every one when
/// empty) drawn, the rest sent as the read answered them; a list of rows is left to the
/// settings page.
fn asked_of(
    arena: std.mem.Allocator,
    all: []const PageField,
    names: []const []const u8,
) Error![]const FieldItem {
    std.debug.assert(all.len <= 256);

    var asked: std.ArrayList(FieldItem) = .empty;

    for (all) |field| {
        const named = names.len == 0 or for (names) |name| {
            if (std.mem.eql(u8, name, field.name)) {
                break true;
            }
        } else false;

        if (std.mem.eql(u8, field.kind, "rows")) {
            continue;
        }

        try asked.append(arena, .{
            .asked = named,
            .name = field.name,
            .label = field.label,
            .kind = field.kind,
            .required = field.required,
            .help = field.help,
            .value = field.value,
            .choices = try choices_of(arena, field.choices),
        });
    }

    return asked.items;
}

/// A field's choices in the view's own shape.
fn choices_of(
    arena: std.mem.Allocator,
    choices: @FieldType(PageField, "choices"),
) Error!@FieldType(FieldItem, "choices") {
    std.debug.assert(choices.len <= 1 << 16);

    const Choice = @typeInfo(@FieldType(FieldItem, "choices")).pointer.child;
    const out = try arena.alloc(Choice, choices.len);

    for (choices, out) |choice, *one| {
        one.* = .{
            .value = choice.value,
            .label = choice.label,
        };
    }

    return out;
}

fn label_of(session: *const Session, plugin: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);

    const summary = labels.summary_of(&session.ctx, plugin);

    return session.declared_by(plugin, model.plugin_label.of(plugin, summary));
}

/// The plugins the flow covers, in its order, each with what it asks first.
fn plugins_of(session: *Session, steps: []const StepItem) Error![]const View.PluginsItem {
    std.debug.assert(steps.len > 0);

    var plugins: std.ArrayList(View.PluginsItem) = .empty;

    for (steps) |step| {
        if (step.at != 1) {
            continue;
        }

        try plugins.append(session.arena, .{
            .label = step.plugin_label,
            .asks = step.title,
            .more = step.of - 1,
        });
    }

    return plugins.items;
}

/// The flow closed, at its end or skipped: the steps it names as answered wait no more,
/// the rest are left for later and the bell leads back to them.
fn closed(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, path) orelse return;
    const session = &post.session;
    const back = back_of(post.form.text("back"));
    const shown = shown_of(session) catch |err| return failed(session, err, back);
    const person = session.ctx.caller.user_id() orelse "";
    var answered: std.ArrayList([]const u8) = .empty;

    for (post.form.pairs[0..post.form.len]) |pair| {
        if (std.mem.eql(u8, pair.name, "answered")) {
            try answered.append(session.arena, pair.value);
        }
    }

    if (shown.len > 0 and person.len > 0) {
        const steps = try session.arena.alloc(onboarding.Step, shown.len);

        for (shown, steps) |one, *step| {
            step.* = one.step;
        }

        written(session, steps, answered.items, person) catch |err| {
            return failed(session, err, back);
        };
    }

    return session.response.redirect(.see_other, back);
}

/// The flow's end in one transaction, the notification in the person's language.
fn written(
    session: *Session,
    steps: []const onboarding.Step,
    answered: []const []const u8,
    person: []const u8,
) Failed!void {
    std.debug.assert(person.len > 0);

    const left = steps.len -| answered.len;
    const notice: onboarding.Notice = .{
        .person = person,
        .title = try session.translated("Finish setting up your plugins", .{}),
        .text = try session.translated_count(
            "{count} question is waiting. You can answer it any time.",
            "{count} questions are waiting. You can answer them any time.",
            @max(left, 1),
        ),
    };
    var transaction = try session.ctx.db.transaction();
    errdefer transaction.rollback();

    try onboarding.closed(&session.ctx, steps, answered, notice);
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
