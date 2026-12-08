//! A plugin's own page: the admin's chrome with the plugin frame in the sheet, and the
//! frame's document, drawn by the plugin's read as the person looking at it.
const std = @import("std");
const admin = @import("../admin.zig");
const assets = @import("assets.zig");
const registry = @import("../../server/registry.zig");
const pages = @import("frame/pages.zig");
const panels = @import("frame/panels.zig");
const sections = @import("sections.zig");
const records = @import("../../operations/record.zig");
const document = @import("frame/document.zig");
const model_app = @import("../../model/app.zig");
const sdk = @import("../../sdk.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const plugin_context = @import("../../sdk/plugin/context.zig");
const views = @import("../../publr/plugin/views.zig");
const field_kinds = @import("../../publr/plugin/field_kind_define.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;

pub const prefix = "/admin/plugin";
pub const all = pages.all;
pub const tabs_of = pages.tabs_of;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(prefix ++ "/:plugin/:page", &show);
    router.get(prefix ++ "/:plugin/:page/frame", &frame);
    router.get(prefix ++ "/:plugin/panels/:operation/frame", &panel_frame);
    router.get(prefix ++ "/:plugin/kinds/:kind/frame", &editor_frame);
    router.get(prefix ++ "/:plugin/dimensions/:dimension/frame", &options_frame);
}

/// An installed plugin's views' browser code, for its frame, at
/// `/admin/assets/<version>/plugin/<name>/stores.js` (`rest` is `<name>/stores.js`): beside
/// the admin's runtime, so the `../../publr.js` it was built to import is the very runtime the
/// page loaded. Kept for a year when both the admin's version and the code's own (`?v=`, from
/// `stores_address`) are today's. Code only, as the admin's scripts are, so it is served to
/// the frame's opaque origin without signing in.
pub fn stores(
    request: *Request,
    response: *Response,
    ctx: *Context,
    rest: []const u8,
    current: bool,
) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    const name_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const plugin = rest[0..name_end];

    if (!std.mem.eql(u8, rest[name_end..], "/stores.js")) {
        return response.text(.not_found, "Not Found");
    }

    const session = (try Session.open(request, response, ctx)) orelse return;
    const code = stores_of(&session, plugin) orelse {
        return response.text(.not_found, "Not Found");
    };
    const own = code_version(code);
    const asked = admin.query_param(&session, "v") orelse "";

    try assets.script(response, code, current and std.mem.eql(u8, asked, &own));
}

/// Where `plugin`'s views' browser code is, under the project's `base`, with its own version.
fn stores_address(session: *const Session, base: []const u8, plugin: []const u8) Error![]const u8 {
    std.debug.assert(base.len == 0 or base[0] == '/');
    std.debug.assert(plugin.len > 0);

    const code = stores_of(session, plugin) orelse return "";
    const own = code_version(code);

    return std.fmt.allocPrint(session.arena, "{s}{s}/plugin/{s}/stores.js?v={s}", .{
        base,
        assets.base,
        plugin,
        &own,
    });
}

/// The code's own version: an installed plugin changes it without a new Publr.
fn code_version(code: []const u8) [16]u8 {
    std.debug.assert(code.len > 0);

    var out: [16]u8 = undefined;
    const hash = std.hash.Wyhash.hash(0, code);
    const written = std.fmt.bufPrint(&out, "{x:0>16}", .{hash}) catch unreachable;

    std.debug.assert(written.len == out.len);

    return out;
}

/// The browser code `plugin`'s views bring when it is installed; null for a compiled-in
/// plugin, whose views' code is in the admin's own stores.
fn stores_of(session: *const Session, plugin: []const u8) ?[]const u8 {
    std.debug.assert(session.ctx.now_ms > 0);

    if (plugin.len == 0) {
        return null;
    }

    const sandboxed = session.ctx.sandboxed_plugins orelse return null;

    return sandboxed.stores(plugin);
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const page = try found(&session) orelse return absent(&session);

    session.domain = page.plugin;

    if (page.tabs) {
        return open_first_tab(&session, page);
    }

    if (page.declared()) {
        return @import("frame/form.zig").show(&session, page);
    }

    const query = request.query();
    const separator: []const u8 = if (query.len == 0) "" else "?";
    const src = try std.fmt.allocPrint(session.arena, "{s}/{s}/{s}/frame{s}{s}", .{
        prefix,
        page.plugin,
        page.path,
        separator,
        query,
    });

    const title = try session.declared_by(page.plugin, page.label);
    const operations = try pages.operations_of(&session, page.plugin);

    if (page.bare) {
        return admin.screen(&session, .ok, admin.views.PluginBarePage, .{
            .title = title,
            .src = src,
            .plugin = page.plugin,
            .page = page.path,
            .csrf = session.csrf_token(),
            .operations = operations,
        }, .{
            .settings_path = request.path(),
            .section_page = request.path(),
        });
    }

    if (page.record.len > 0) {
        return record_page(&session, page, title, src, operations);
    }

    const all_pages = try pages.all(&session);
    const parent = pages.parent_of(all_pages, page) orelse {
        const home = try home_of(&session, page.plugin, request.path());

        return admin.screen(&session, .ok, admin.views.PluginPage, .{
            .title = title,
            .src = src,
            .plugin = page.plugin,
            .page = page.path,
            .csrf = session.csrf_token(),
            .operations = operations,
        }, .{
            .settings_path = request.path(),
            .section_page = home,
        });
    };
    // A tab: its tabbed page's header and tab bar over the frame, its entry lit in the menu.
    const header = try pages.header_of(Tab, &session, all_pages, page, parent);

    try admin.screen(&session, .ok, admin.views.PluginTabPage, .{
        .title = title,
        .src = src,
        .plugin = page.plugin,
        .page = page.path,
        .csrf = session.csrf_token(),
        .operations = operations,
        .parent = header.title,
        .description = header.description,
        .tabs = header.tabs,
        .action_label = page.action_label,
        .action_href = page.action_href,
    }, .{
        .settings_path = header.address,
        .section_page = header.address,
    });
}

const Tab = admin.views.PluginTabPage.TabsItem;

/// Where a plugin's page sits in the admin: its own address when a section holds it, else
/// the plugin's page a section holds (an order and Create order under Shop, Orders lit),
/// else its own address, under Settings.
fn home_of(session: *const Session, plugin: []const u8, path: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(path.len > 0);

    const all_sections = try sections.all(session);

    if (sections.holding_page(all_sections, path) != null) {
        return path;
    }

    for (try pages.all(session)) |one| {
        if (!std.mem.eql(u8, one.plugin, plugin)) {
            continue;
        }

        const href = try one.href(session.arena);

        if (sections.holding_page(all_sections, href) != null) {
            return href;
        }
    }

    return path;
}

/// A page drawing a record in place of the form: the frame, and beside it the panels
/// plugins add to the record's type, each told the record (`?id=`), as beside a form.
fn record_page(
    session: *Session,
    page: pages.Page,
    title: []const u8,
    src: []const u8,
    operations: []const []const u8,
) Error!void {
    std.debug.assert(page.record.len > 0);
    std.debug.assert(src.len > 0);

    const id = std.Uri.percentDecodeInPlace(
        try session.arena.dupe(u8, query_param(session.request.query(), "id")),
    );
    var shown: std.ArrayList(Item) = .empty;

    if (id.len > 0) {
        const held = try held_fields(session, id);

        for (try panels.for_type(session, page.record)) |panel| {
            // A field's help belongs under the form's field; there is no form here.
            if (panel.field.len > 0 or !panels.shows(panel, held)) {
                continue;
            }

            const own = try pages.operations_of(session, panel.plugin);

            try shown.append(session.arena, .{
                .label = panel.label,
                .plugin = panel.plugin,
                .from = try panels.from_of(session, panel.plugin),
                .src = try std.fmt.allocPrint(
                    session.arena,
                    prefix ++ "/{s}/panels/{s}/frame?record={s}",
                    .{ panel.plugin, panel.operation, id },
                ),
                .operations = try std.mem.join(session.arena, ",", own),
            });
        }
    }

    const list = try std.fmt.allocPrint(session.arena, "/admin/content?type={s}", .{page.record});
    const parents = try session.arena.dupe(Parent, &.{.{
        .label = try type_label(session, page.record),
        .href = list,
    }});
    const types = try session.arena.dupe([]const u8, &.{page.record});

    try admin.screen(session, .ok, admin.views.PluginRecordPage, .{
        .title = try record_title(session, id, title),
        .parents = parents,
        .src = src,
        .plugin = page.plugin,
        .page = page.path,
        .csrf = session.csrf_token(),
        .operations = operations,
        .panels = shown.items,
    }, .{
        // Under the type's own section and entry, where its list is; else where the
        // plugin's own page is (Orders, for an order).
        .content = .{
            .filters = .{
                .types = types,
            },
        },
        .section_page = try home_of(session, page.plugin, session.request.path()),
    });
}

const Item = admin.views.PluginRecordPage.PanelsItem;
const Parent = admin.views.PluginRecordPage.ParentsItem;

/// The value of `name` in a query string, still encoded; empty when it is not there.
fn query_param(query: []const u8, name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);

    var pairs = std.mem.splitScalar(u8, query, '&');

    while (pairs.next()) |pair| {
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

        if (std.mem.eql(u8, pair[0..equals], name)) {
            return pair[equals + 1 ..];
        }
    }

    return "";
}

/// The record's title, as its list shows it; `fallback` when there is none to read.
fn record_title(session: *Session, id: []const u8, fallback: []const u8) Error![]const u8 {
    std.debug.assert(fallback.len > 0);

    if (id.len == 0) {
        return fallback;
    }

    const got = registry.SDK.dispatch(&session.ctx, records.Get, .{
        .id = id,
        .purpose = .edit,
    }) catch return fallback;

    return if (got.record.title.len > 0) got.record.title else fallback;
}

/// The record's fields as the viewer reads them, for the panels of the providers it chose;
/// null when it is not there.
fn held_fields(session: *Session, id: []const u8) Error!?std.json.Value {
    std.debug.assert(id.len > 0);
    std.debug.assert(session.signed_in());

    const got = registry.SDK.dispatch(&session.ctx, records.Get, .{
        .id = id,
        .purpose = .edit,
    }) catch return null;

    return std.json.parseFromSliceLeaky(std.json.Value, session.arena, got.document.text, .{}) catch
        null;
}

/// The type's name as its list shows it; its handle when it is not there.
fn type_label(session: *Session, handle: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);

    const definitions = @import("../../operations/content_type.zig");
    const def = registry.SDK.dispatch(&session.ctx, definitions.Get, .{
        .type = handle,
    }) catch return handle;

    return @import("nouns.zig").label_of(session, def.definition);
}

/// The frame's document. The plugin's read takes the address's query string; a failure is
/// told inside the frame, which keeps the admin around it.
pub fn frame(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const page = try found(&session) orelse return response.text(.not_found, "Not Found");

    session.domain = page.plugin;

    if (page.declared() or page.tabs) {
        return response.text(.not_found, "Not Found");
    }

    const asked = .{
        .query = request.query(),
        .base = session.project.admin_path(),
    };

    look(&session, page.path);
    try serve_frame(&session, page.operation, asked, .page);
}

/// A panel's document, `?record=<id>`: the panel's read told the record and the base path.
/// The record decides the type, so a panel shows only on records of its own type. A field's
/// help (`Panel.field`) may be on a new record, `?type=<handle>` then, and its view's
/// `ctx.value` is `?value=<text>`, the field's value as the form holds it: text.
pub fn panel_frame(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const plugin = request.param("plugin") orelse "";
    const operation = request.param("operation") orelse "";
    const record = admin.query_param(&session, "record") orelse "";
    const asked_type = admin.query_param(&session, "type") orelse "";

    if (plugin.len == 0 or operation.len == 0 or (record.len == 0 and asked_type.len == 0)) {
        return response.text(.not_found, "Not Found");
    }

    var reading = session;
    const handle = if (record.len == 0) asked_type else blk: {
        const got = registry.SDK.dispatch(&reading.ctx, records.Get, .{
            .id = record,
            .purpose = .edit,
        }) catch return response.text(.not_found, "Not Found");

        break :blk got.record.type;
    };
    const panel = try panels.find(&session, plugin, operation, handle) orelse {
        return response.text(.not_found, "Not Found");
    };

    if (record.len == 0 and panel.field.len == 0) {
        return response.text(.not_found, "Not Found");
    }

    const asked = .{
        .record = record,
        .base = session.project.admin_path(),
    };

    look(&session, "");

    if (panel.field.len > 0) {
        const held = admin.query_param(&session, "value") orelse "";

        session.ctx.view.editor = .{
            .value = .{
                .string = held,
            },
        };
    }

    try serve_frame(&session, panel.operation, asked, .panel);
}

/// A field kind's editor, `?value=<json>&placeholder=<text>`: the plugin's view drawn with
/// the value the form holds and the field's options in its `ctx`.
pub fn editor_frame(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const plugin = request.param("plugin") orelse "";
    const name = request.param("kind") orelse "";
    const id = try std.fmt.allocPrint(session.arena, "{s}.{s}", .{ plugin, name });
    const kind = registry.find_kind(&session.ctx, id) orelse {
        return response.text(.not_found, "Not Found");
    };
    const draw = kind.editor orelse return response.text(.not_found, "Not Found");
    const text = admin.query_param(&session, "value") orelse "";
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, session.arena, text, .{}) catch
        std.json.Value.null;
    // A struct kind's value is kept as its JSON text: the editor is told the struct.
    const value = if (parsed == .string)
        std.json.parseFromSliceLeaky(std.json.Value, session.arena, parsed.string, .{}) catch
            parsed
    else
        parsed;
    const base = session.project.admin_path();

    look(&session, "");
    session.ctx.view.editor = .{
        .value = value,
        .options = .{
            .placeholder = admin.query_param(&session, "placeholder") orelse "",
        },
    };

    const html = draw(&session.ctx, id, base) orelse
        "<p class=\"p-8\">This editor could not be drawn.</p>";

    try send(&session, base, html);
}

/// A dimension's setting on the field panel, `?value=<value>`: the owner's `.options` view
/// drawn with the value of its field option the field holds (null for none) in its `ctx`.
pub fn options_frame(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const plugin = request.param("plugin") orelse "";
    const name = request.param("dimension") orelse "";
    const dimension = site_dimensions.find(&session.ctx, name) orelse {
        return response.text(.not_found, "Not Found");
    };

    if (!dimension.field.drawn or !std.mem.eql(u8, dimension.plugin, plugin)) {
        return response.text(.not_found, "Not Found");
    }

    const held = admin.query_param(&session, "value") orelse "";
    const base = session.project.admin_path();

    look(&session, "");
    session.ctx.view.editor = .{
        .value = if (held.len == 0) .null else .{
            .string = held,
        },
    };

    const html = options_drawn(&session.ctx, dimension, base) orelse
        "<p class=\"p-8\">This setting could not be drawn.</p>";

    try send(&session, base, html);
}

/// The owner's `.options` view drawn whole: compiled in, here; installed, in its sandbox.
fn options_drawn(ctx: *sdk.Ctx, dimension: site_dimensions.Setting, base: []const u8) ?[]const u8 {
    std.debug.assert(dimension.field.drawn);
    std.debug.assert(ctx.view.editor != null);

    inline for (registry.dimensions) |native| {
        if (comptime native.api.field.drawn) {
            if (std.mem.eql(u8, native.setting.name, dimension.name)) {
                var wrapped: plugin_context.HostApi = .{
                    .inner = ctx,
                };

                return views.render(wrapped.ctx(), base, native.api.field.view, .{}) catch null;
            }
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return null;
    const id = std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ dimension.plugin, dimension.name }) catch
        return null;
    const input = sdk.stringify(ctx.arena, field_kinds.Drawn{
        .base = base,
    }) catch return null;
    const answered = sandboxed.extra(ctx, .dimension_options, id, input) catch return null;

    return std.json.parseFromSliceLeaky([]const u8, ctx.arena, answered, .{
        .allocate = .alloc_always,
    }) catch null;
}

/// The frame's read is told who is looking and the page, for its view's `ctx`.
fn look(session: *Session, path: []const u8) void {
    std.debug.assert(session.signed_in());

    session.ctx.view = .{
        .person = .{
            .name = session.identity.display_name,
            .email = session.identity.email,
        },
        .page = .{
            .path = path,
            .query = session.request.query(),
        },
    };
}

/// The frame's document, drawn by `operation` from `asked`; a failure is told inside the
/// frame, which keeps the admin around it. A panel is drawn by its view
/// (`publr.views.render`), a whole document; anything else is told as a failure.
fn serve_frame(
    session: *Session,
    operation: []const u8,
    asked: anytype,
    shown: enum { page, panel },
) Error!void {
    std.debug.assert(operation.len > 0);
    std.debug.assert(session.signed_in());

    const base = session.project.admin_path();
    const html = drawn(session, operation, asked, shown == .panel) catch |err| blk: {
        const text = if (err == error.Failed and session.ctx.failure != null)
            session.ctx.failure.?.message
        else if (err == error.NotAView)
            "This panel's read answers markup of its own; a panel draws its view with " ++
                "publr.views.render on the PanelPage layout."
        else
            @errorName(err);

        break :blk try std.fmt.allocPrint(session.arena, "<p class=\"p-8\">{s}</p>", .{
            try escaped(session.arena, text),
        });
    };

    try send(session, base, html);
}

/// `html` as the frame's document, under the policy that sandboxes it whatever opens it.
fn send(session: *Session, base: []const u8, html: []const u8) Error!void {
    std.debug.assert(base.len == 0 or base[0] == '/');
    std.debug.assert(html.len > 0);

    const response = session.response;
    const plugin = session.request.param("plugin") orelse "";
    var out: std.Io.Writer.Allocating = .init(session.arena);
    const own = if (plugin.len > 0) try stores_address(session, base, plugin) else "";

    document.write(&out.writer, base, html, session.ctx.view, own) catch {
        return error.OutOfMemory;
    };
    const project = session.project;
    const admin_address = if (project.split()) project.admin_origin else project.site_origin;

    try response.set_header("Content-Security-Policy", try document.policy_for(
        session.arena,
        model_app.origin_of(admin_address),
    ));
    try response.set_header("Cache-Control", "no-store");
    try response.set_header("Referrer-Policy", "no-referrer");
    try response.set_header("X-Content-Type-Options", "nosniff");
    try response.html(.ok, out.written());
}

/// A tabbed page opens on its first tab the viewer may see; with none it is not there.
fn open_first_tab(session: *Session, page: pages.Page) Error!void {
    std.debug.assert(page.tabs);

    var buffer: [128]u8 = undefined;
    const all_pages = try pages.all(session);
    const tabs = try pages.tabs_of(session.arena, all_pages, page.named(&buffer));

    if (tabs.len == 0) {
        return absent(session);
    }

    try session.response.redirect(.see_other, try tabs[0].href(session.arena));
}

fn absent(session: *const Session) Error!void {
    std.debug.assert(session.signed_in());

    const text = try session.translated(
        "No page of a plugin you may open is at this address.",
        .{},
    );
    const heading = try session.translated("No such page", .{});

    try admin.message(session, heading, text, &.{}, "/admin/settings", .{});
}

fn found(session: *const Session) Error!?pages.Page {
    std.debug.assert(session.signed_in());

    const plugin = session.request.param("plugin") orelse return null;
    const path = session.request.param("page") orelse return null;

    std.debug.assert(plugin.len > 0);

    return pages.find(session, plugin, path);
}

/// What the plugin's read answers as `html`; a view's whole document when `view` is asked.
fn drawn(session: *Session, operation: []const u8, asked: anytype, view: bool) ![]const u8 {
    std.debug.assert(operation.len > 0);
    std.debug.assert(session.signed_in());

    const input = try std.json.Stringify.valueAlloc(session.arena, asked, .{});
    const output = try registry.SDK.call_json(&session.ctx, operation, input);
    const Drawn = struct {
        html: []const u8,
    };
    const parsed = try std.json.parseFromSliceLeaky(Drawn, session.arena, output, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });

    if (view and !document.whole(parsed.html)) {
        return error.NotAView;
    }

    return parsed.html;
}

fn escaped(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    std.debug.assert(text.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);

    for (text) |char| {
        const written = switch (char) {
            '<' => out.writer.writeAll("&lt;"),
            '>' => out.writer.writeAll("&gt;"),
            '&' => out.writer.writeAll("&amp;"),
            else => out.writer.writeByte(char),
        };

        written catch return error.OutOfMemory;
    }

    std.debug.assert(out.written().len >= text.len);

    return out.written();
}
