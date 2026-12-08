//! Settings › AI › BYOK: the model providers added, a row each, and each provider's own page:
//! its key, its model, whether conversations use it, a test, and Remove. Add provider is the
//! list's dialog (`ui/components/AddProvider.ptsx`), which installs one and keeps its key.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const providers = @import("../../operations/ai/providers.zig");
const setup = @import("../../operations/ai/setup.zig");
const secret = @import("../../operations/secret.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const frame_pages = @import("frame/pages.zig");
const activity = @import("activity.zig");
const plugin_pages = @import("plugins.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

/// Settings › AI, a tabbed page plugins' tabs may fill; it opens on the first.
pub const tabbed = "/admin/settings/ai";
/// Its own tab, the list of providers on your own keys.
pub const back = frame_pages.ai_keys_address;

/// What the key field holds while a key is kept: dots, never the key. Posted back unchanged,
/// it leaves the key as it is.
const key_mask = "••••••••••••••••";

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(tabbed, &first_tab);
    router.get(back, &show);
    router.get(back ++ "/:plugin", &provider_page);
    router.get(back ++ "/:plugin/permissions", &permissions_page);
    router.post(back ++ "/:plugin", &save);
    router.post(back ++ "/:plugin/remove", &remove);
    router.post(tabbed ++ "/test", &test_provider);
}

/// `/admin/settings/ai`: its first tab, a plugin's when one adds itself, else its own.
fn first_tab(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const tabs = try frame_pages.own_tabs_of(Tab, &session, frame_pages.ai);

    if (tabs.len == 0) {
        return admin.fail(&session, error.Denied, "/admin/settings");
    }

    return response.redirect(.see_other, tabs[0].href);
}

const Tab = views.SettingsAi.TabsItem;
const Row = views.SettingsAi.ProvidersItem;

/// `GET /admin/settings/ai/keys`: the providers added, each a row leading to its page.
pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const said = admin.query_param(&session, "said") orelse "";
    const listed = registry.SDK.dispatch(&session.ctx, providers.Providers, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const states = try states_of(&session, listed.providers);
    const rows = try arena.alloc(Row, listed.providers.len);

    for (listed.providers, rows, states) |provider, *row, state| {
        const description = provider.description;

        row.* = .{
            .label = description.label,
            .href = try std.fmt.allocPrint(arena, back ++ "/{s}", .{provider.plugin}),
            .model = model_label(description.models, wanted_model(provider, listed.model)),
            .key = if (description.key == null)
                "none"
            else if (provider.key_set)
                "set"
            else
                "missing",
            .chosen = provider.chosen,
            .pending = state.pending,
        };
    }

    try admin.screen(&session, .ok, views.SettingsAi, .{
        .tabs = try frame_pages.own_tabs_of(Tab, &session, frame_pages.ai),
        .providers = rows,
        .notice = try notice_of(&session, said),
    }, .{
        .settings_path = tabbed,
    });
}

fn notice_of(session: *const admin.Session, said: []const u8) Error![]const u8 {
    std.debug.assert(said.len <= 64 << 10);

    if (std.mem.eql(u8, said, "added")) {
        return session.translated("Provider added. Its key will not be shown again.", .{});
    }

    if (std.mem.eql(u8, said, "removed")) {
        return session.translated("Provider removed. It waits in the Trash; its key is gone.", .{});
    }

    if (std.mem.eql(u8, said, "key_kept")) {
        return session.translated(
            "Provider removed, but its key could not be forgotten: remove it under " ++
                "Settings › Security › Secrets.",
            .{},
        );
    }

    if (std.mem.eql(u8, said, "saved")) {
        return session.translated("Saved.", .{});
    }

    if (std.mem.eql(u8, said, "used")) {
        return session.translated("Saved. Conversations use this provider now.", .{});
    }

    return "";
}

/// The model a provider answers with: the one chosen while it is in use, else its default.
fn wanted_model(provider: providers.Listed, chosen_model: []const u8) []const u8 {
    std.debug.assert(provider.plugin.len > 0);

    if (provider.chosen and chosen_model.len > 0) {
        return chosen_model;
    }

    return provider.description.default_model;
}

/// A model's name as its provider gives it; the id when the provider does not list it.
fn model_label(models: anytype, id: []const u8) []const u8 {
    std.debug.assert(id.len <= 1 << 10);

    for (models) |model| {
        if (std.mem.eql(u8, model.id, id)) {
            return model.label;
        }
    }

    return id;
}

/// What the plugin list says of a provider: whether it is installed (so it can be removed;
/// one compiled in cannot), and whether what it asks for waits for approval.
const State = struct {
    installed: bool = false,
    pending: bool = false,
};

/// Each provider's state, read from the plugins a page at a time.
fn states_of(session: *admin.Session, listed: []const providers.Listed) Error![]State {
    std.debug.assert(session.signed_in());

    const states = try session.arena.alloc(State, listed.len);
    const page_size = @import("../../sdk/operation.zig").page_limit_max;
    var offset: u32 = 0;

    @memset(states, .{});

    while (true) : (offset += page_size) {
        const scratch = try session.ctx.scratch();
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        var paged = session.ctx;

        paged.arena = scratch.allocator();

        const plugins = registry.SDK.dispatch(&paged, plugin_operations.List, .{
            .offset = offset,
            .limit = page_size,
        }) catch |err| {
            // Without the list, nothing is marked: no Remove, no Approve; the page draws.
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            return states;
        };

        for (plugins.plugins) |plugin| {
            for (listed, states) |provider, *state| {
                if (std.mem.eql(u8, plugin.name, provider.plugin)) {
                    state.installed = true;
                    state.pending = plugin.pending > 0;
                }
            }
        }

        if (plugins.plugins.len < page_size) {
            return states;
        }
    }
}

/// `GET /admin/settings/ai/keys/:plugin`: one provider, its key and model to edit.
fn provider_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "plugin", back) orelse return;
    const said = admin.query_param(&session, "said") orelse "";

    try provider_screen(&session, name, .ok, try notice_of(&session, said), "");
}

fn provider_screen(
    session: *admin.Session,
    name: []const u8,
    status: admin.Status,
    notice: []const u8,
    problem: []const u8,
) Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(notice.len == 0 or problem.len == 0);

    const listed = registry.SDK.dispatch(&session.ctx, providers.Providers, .{}) catch |err| {
        return admin.fail(session, err, back);
    };
    const index = index_of(listed.providers, name) orelse {
        return admin.fail(session, error.NotFound, back);
    };
    const provider = listed.providers[index];
    const state = (try states_of(session, listed.providers[index .. index + 1]))[0];
    const description = provider.description;
    const arena = session.arena;
    const wanted = wanted_model(provider, listed.model);
    const models = try arena.alloc(views.SettingsAiProvider.ModelsItem, description.models.len);

    for (description.models, models) |model, *shown| {
        shown.* = .{
            .id = model.id,
            .label = model.label,
            .selected = std.mem.eql(u8, model.id, wanted),
        };
    }

    const given = description.key;
    const kept = if (given) |found| try kept_of(session, found.secret) else null;
    const page = try std.fmt.allocPrint(arena, back ++ "/{s}", .{name});

    try admin.screen(session, status, views.SettingsAiProvider, .{
        .tabs = try tabs_of(views.SettingsAiProvider.TabsItem, session, page, .setup),
        .plugin = name,
        .label = description.label,
        .action = page,
        .remove_action = try std.fmt.allocPrint(arena, "{s}/remove", .{page}),
        .removable = state.installed,
        .chosen = provider.chosen,
        .pending = state.pending,
        .permissions_href = try std.fmt.allocPrint(arena, "{s}/permissions", .{page}),
        .has_key = given != null,
        .key_secret = if (given) |found| found.secret else "",
        .key_mask = if (provider.key_set) key_mask else "",
        .key_source = if (kept) |found| found.source else "missing",
        .key_saved = if (kept) |found| try saved_on(arena, found) else "",
        .key_url = if (given) |found| found.create_url else "",
        .key_steps = if (given) |found| found.steps else &.{},
        .models = models,
        .notice = notice,
        .problem = problem,
    }, .{
        .settings_path = tabbed,
    });
}

const Lit = enum { setup, permissions };

/// A provider's tabs: Setup (its key and model) and Permissions (what its plugin may do).
fn tabs_of(
    comptime Shown: type,
    session: *const admin.Session,
    page: []const u8,
    lit: Lit,
) Error![]const Shown {
    std.debug.assert(page.len > back.len);

    const tabs = try session.arena.alloc(Shown, 2);

    tabs[0] = .{
        .label = try session.translated("Setup", .{}),
        .href = page,
        .active = lit == .setup,
    };
    tabs[1] = .{
        .label = try session.translated("Permissions", .{}),
        .href = try std.fmt.allocPrint(session.arena, "{s}/permissions", .{page}),
        .active = lit == .permissions,
    };

    return tabs;
}

/// `GET /admin/settings/ai/keys/:plugin/permissions`: what the provider's plugin may do, the
/// switches its plugin page has, saved back here.
fn permissions_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "plugin", back) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, providers.Providers, .{}) catch |err| {
        return admin.fail(&session, err, back);
    };
    const index = index_of(listed.providers, name) orelse {
        return admin.fail(&session, error.NotFound, back);
    };
    const Asked = views.SettingsAiPermissions.RequestsItem;
    const found = try plugin_pages.permissions_of(Asked, &session, name) orelse return;
    const page = try std.fmt.allocPrint(session.arena, back ++ "/{s}", .{name});

    try admin.screen(&session, .ok, views.SettingsAiPermissions, .{
        .tabs = try tabs_of(views.SettingsAiPermissions.TabsItem, &session, page, .permissions),
        .label = listed.providers[index].description.label,
        .requests = found.requests,
        .built_in = found.built_in,
        .action = found.action,
        .back_to = try std.fmt.allocPrint(session.arena, "{s}/permissions", .{page}),
        .plugin_href = try std.fmt.allocPrint(session.arena, "/admin/settings/plugins/{s}", .{
            name,
        }),
    }, .{
        .settings_path = tabbed,
    });
}

fn index_of(listed: []const providers.Listed, name: []const u8) ?u32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(listed.len <= std.math.maxInt(u32));

    for (listed, 0..) |provider, index| {
        if (std.mem.eql(u8, provider.plugin, name)) {
            return @intCast(index);
        }
    }

    return null;
}

/// The secret `name` as the vault lists it, a page at a time; null when it is not listed.
fn kept_of(session: *admin.Session, name: []const u8) Error!?secret.Listed {
    std.debug.assert(name.len > 0);

    const page_size: u32 = 50;
    var offset: u32 = 0;

    while (true) : (offset += page_size) {
        const page = registry.SDK.dispatch(&session.ctx, secret.List, .{
            .limit = page_size,
            .offset = offset,
        }) catch |err| {
            // Who may not list secrets sees the field without the day it was saved.
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            return null;
        };

        for (page.secrets) |one| {
            if (std.mem.eql(u8, one.name, name)) {
                return one;
            }
        }

        if (page.secrets.len < page_size) {
            return null;
        }
    }
}

/// The day a kept key was saved; empty for one from the environment or none.
fn saved_on(arena: std.mem.Allocator, kept: secret.Listed) Error![]const u8 {
    std.debug.assert(kept.name.len > 0);

    if (!std.mem.eql(u8, kept.source, "kept") or kept.updated_at <= 0) {
        return "";
    }

    return (try activity.when_of(arena, kept.updated_at)).date;
}

/// `POST /admin/settings/ai/keys/:plugin`: its key when a new one is pasted, its model while
/// it is in use, and with `use` it put in use with the model chosen.
fn save(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "plugin", back) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, providers.Providers, .{}) catch |err| {
        return admin.fail(session, err, back);
    };
    const index = index_of(listed.providers, name) orelse {
        return admin.fail(session, error.NotFound, back);
    };
    const provider = listed.providers[index];
    const value = std.mem.trim(u8, post.form.text("value") orelse "", " \t\r\n");

    if (provider.description.key) |given| {
        if (value.len > 0 and !std.mem.eql(u8, value, key_mask)) {
            _ = registry.SDK.dispatch(&session.ctx, secret.Set, .{
                .name = given.secret,
                .value = value,
            }) catch |err| {
                const whole = try session.translated("Paste the whole key.", .{});

                return refused(session, name, err, whole);
            };
        }
    }

    const use = post.form.text("use") != null;

    if (use or provider.chosen) {
        _ = registry.SDK.dispatch(&session.ctx, providers.Choose, .{
            .provider = name,
            .model = post.form.text("model") orelse "",
        }) catch |err| {
            const invalid = try session.translated(
                "That model is not one the provider offers.",
                .{},
            );

            return refused(session, name, err, invalid);
        };
    }

    const next = try std.fmt.allocPrint(session.arena, back ++ "/{s}?said={s}", .{
        name,
        if (use) "used" else "saved",
    });

    try response.redirect(.see_other, next);
}

/// `POST /admin/settings/ai/keys/:plugin/remove`: its plugin uninstalled into the Trash,
/// then its key forgotten. Refused, the key stays.
fn remove(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "plugin", back) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, providers.Providers, .{}) catch |err| {
        return admin.fail(session, err, back);
    };
    const index = index_of(listed.providers, name) orelse {
        return admin.fail(session, error.NotFound, back);
    };
    const given = listed.providers[index].description.key;

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.Remove, .{
        .name = name,
    }) catch |err| {
        return refused(session, name, err, "");
    };

    if (given) |found| {
        _ = registry.SDK.dispatch(&session.ctx, secret.Remove, .{
            .name = found.secret,
        }) catch |err| {
            // The provider is gone already: the list says its key could not be forgotten.
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            std.log.warn("ai: {s} removed, its key {s} kept: {t}", .{ name, found.secret, err });

            return response.redirect(.see_other, back ++ "?said=key_kept");
        };
    }

    try response.redirect(.see_other, back ++ "?said=removed");
}

/// The test runs in the background: the provider's page comes back with its id (`tested`),
/// and shows the answer once it lands.
fn test_provider(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = post.form.text("provider") orelse "";

    if (name.len == 0) {
        return admin.fail(session, error.NotFound, back);
    }

    const tested = registry.SDK.dispatch(&session.ctx, setup.Test, .{
        .provider = name,
    }) catch |err| {
        return refused(session, name, err, "");
    };
    const next = try std.fmt.allocPrint(session.arena, back ++ "/{s}?tested={s}", .{
        name,
        tested.asked,
    });

    try response.redirect(.see_other, next);
}

/// The provider's page again with why a post was refused: the operation's own words when
/// it gave any.
fn refused(
    session: *admin.Session,
    name: []const u8,
    err: anyerror,
    invalid: []const u8,
) Error!void {
    std.debug.assert(@errorName(err).len > 0);

    if (err == error.OutOfMemory) {
        return error.OutOfMemory;
    }

    const problem = if (session.ctx.failure) |failure|
        failure.message
    else if ((err == error.Invalid or err == error.Unavailable) and invalid.len > 0)
        invalid
    else
        @errorName(err);

    try provider_screen(session, name, .unprocessable_content, "", problem);
}
