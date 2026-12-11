//! Accounts in the admin: the list under Settings, and one account's form.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const store = @import("../../store.zig");
const user_operations = @import("../../operations/user.zig");
const role_operations = @import("../../operations/role.zig");
const settings_nav = @import("settings_nav.zig");
const frame_pages = @import("frame/pages.zig");
const fields = @import("fields.zig");
const editor = @import("editor.zig");
const model = @import("../../model.zig");
const identity_operations = @import("../../operations/identity.zig");
const sign_in_model = @import("../../model/sign_in.zig");
const Extended = @import("../../sdk/extended.zig").Extended;
const view_columns = @import("content/view_columns.zig");
const Json = @import("../../publr/operation.zig").Json;

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const Def = model.field.Def;
const Value = std.json.Value;
const Problem = views.UserForm.ProblemsItem;

pub const back = "/admin/settings/users";
const page_size: u32 = 50;

/// What the form shows: the account, or what was typed for a new one.
const Shape = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    email: []const u8 = "",
    /// The roles the account holds, by name.
    roles: []const []const u8 = &.{},
    invited: bool = false,
    link: []const u8 = "",
    problem: []const u8 = "",
    /// The custom fields that apply to the account, and its values; none for a new one.
    defs: []const Def = &.{},
    document: ?Value = null,
    problems: []const Problem = &.{},
};

pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const page = admin.pager.page_of(&session, page_size);
    const offset = page.offset();
    const all_columns = try registry.all_columns(&session.ctx);
    const sort = sort_of(&session, all_columns);
    const listed = registry.SDK.dispatch(&session.ctx, user_operations.List, .{
        .offset = offset,
        .limit = page.size,
        .sort = sort,
    }) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Users.UsersItem, listed.users.len);
    const me = session.ctx.caller.user_id() orelse "";
    const roles = try roles_in(&session);
    const columns = try columns_of(arena, all_columns, sort);
    const Hidden = user_operations.columns.Columns;
    const hidden = registry.SDK.dispatch(&session.ctx, Hidden, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };

    for (listed.users, rows) |user, *row| {
        row.* = .{
            .href = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, user.id }),
            .name = user.display_name,
            .email = user.email,
            .roles = try labels_of(arena, roles, user.roles),
            .active = user.active,
            .me = std.mem.eql(u8, user.id, me),
            .cells = try cells_of(arena, session.zone.rule, all_columns, listed.extended, user.id),
        };
    }

    const path = if (sort.len == 0)
        back
    else
        try std.fmt.allocPrint(arena, "{s}?sort={s}", .{ back, sort });
    const pages = try admin.pager.bar(
        views.Users.SizesItem,
        views.Users.Page_optionsItem,
        &session,
        path,
        page,
        @intCast(rows.len),
        listed.total,
    );

    try admin.screen(&session, .ok, views.Users, .{
        .users = rows,
        .columns = columns,
        .hidden = hidden.hidden,
        .range = pages.range,
        .page = pages.page,
        .pages = pages.pages,
        .page_href = pages.page_href,
        .page_options = pages.page_options,
        .sizes = pages.sizes,
        .tabs = try frame_pages.own_tabs_of(views.Users.TabsItem, &session, frame_pages.users),
    }, .{});
}

/// The column the list is sorted on (`?sort=loyalty.points`, `-` descending): only a field
/// a plugin stores on accounts; anything else leaves it oldest first.
fn sort_of(session: *const Session, all_columns: []const registry.Column) []const u8 {
    std.debug.assert(session.signed_in());

    const asked = admin.query_param(session, "sort") orelse return "";
    const field = if (std.mem.startsWith(u8, asked, "-")) asked[1..] else asked;

    for (all_columns) |column| {
        if (column.stored and column.on("users") and std.mem.eql(u8, column.field, field)) {
            return asked;
        }
    }

    return "";
}

/// Plugins' columns on People, after core's, each sorting the list when its field is stored.
fn columns_of(
    arena: std.mem.Allocator,
    all_columns: []const registry.Column,
    sort: []const u8,
) Error![]const views.Users.ColumnsItem {
    var columns: std.ArrayList(views.Users.ColumnsItem) = .empty;

    std.debug.assert(sort.len <= model.field.path_len_max + 1);

    for (all_columns) |column| {
        if (!column.on("users")) {
            continue;
        }

        const ascending = std.mem.eql(u8, sort, column.field);
        const descending = sort.len > 1 and std.mem.eql(u8, sort[1..], column.field);

        try columns.append(arena, .{
            .field = column.field,
            .label = column.label,
            .kind = @tagName(column.kind),
            .sort_href = if (!column.stored)
                ""
            else
                try std.fmt.allocPrint(arena, "{s}?sort={s}{s}", .{
                    back,
                    if (ascending) "-" else "",
                    column.field,
                }),
            .sorted = if (ascending) "ascending" else if (descending) "descending" else "",
        });
    }

    return columns.items;
}

/// One account's value in each plugin column, as text drawn by the column's kind; empty
/// where nothing extended the row.
fn cells_of(
    arena: std.mem.Allocator,
    zone: []const u8,
    all_columns: []const registry.Column,
    extended: Extended,
    id: []const u8,
) Error![]const views.Users.CellsItem {
    var cells: std.ArrayList(views.Users.CellsItem) = .empty;

    for (all_columns) |column| {
        if (!column.on("users")) {
            continue;
        }

        const kind = switch (column.kind) {
            .number => "number",
            .money => "money",
            .date => "datetime",
            .text, .status, .link => "string",
        };

        try cells.append(arena, .{
            .text = try view_columns.text_of(arena, kind, extended.get(id, column.field), .{
                .zone = zone,
            }),
        });
    }

    return cells.items;
}

pub fn new_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;

    try render_form(&session, .ok, .{});
}

pub fn create(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back ++ "/new") orelse return;
    const session = &post.session;
    const password = post.form.text("password");
    var shape: Shape = .{
        .name = post.form.text("display_name") orelse "",
        .email = post.form.text("email") orelse "",
        .roles = try roles_of(session, &post.form),
    };
    const created = registry.SDK.dispatch(&session.ctx, user_operations.Create, .{
        .email = shape.email,
        .display_name = shape.name,
        .roles = shape.roles,
        .password = password,
        .password_link = password == null,
    }) catch |err| {
        const said = try reason(session, err, .create);

        shape.problem = said orelse return admin.fail(session, err, back);

        return render_form(session, .unprocessable_content, shape);
    };

    if (created.link) |link| {
        shape.id = created.user_id;
        shape.invited = true;
        shape.link = link.path;

        return render_form(session, .ok, shape);
    }

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        created.user_id,
    }));
}

pub fn edit(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const id = try admin.param(&session, "id", back) orelse return;
    const shape = try load(&session, id) orelse return;

    try render_form(&session, .ok, shape);
}

pub fn update(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const form = &post.form;
    const id = try admin.param(session, "id", back) orelse return;
    var shape = try load(session, id) orelse return;
    const me = session.ctx.caller.user_id() orelse "";

    // The signed-in user's own roles are fixed on the form, so they are not posted.
    if (!std.mem.eql(u8, id, me)) {
        shape.roles = try roles_of(session, form);
    }

    shape.name = form.text("display_name") orelse "";

    if (try reshaped(session, &shape, form)) {
        return;
    }

    const form_defs = try editor.varied(session, shape.defs, .{});
    const document = try fields.decode.document_of(
        session.arena,
        admin.kinds_of(session),
        session.zone.rule,
        form_defs,
        form,
    ) orelse {
        return admin.fail(session, error.Invalid, back);
    };
    _ = registry.SDK.dispatch(&session.ctx, user_operations.Update, .{
        .user = id,
        .display_name = shape.name,
        .roles = shape.roles,
        .document = document,
    }) catch |err| {
        const said = try reason(session, err, .update);

        shape.problem = said orelse return admin.fail(session, err, back);
        shape.problems = try problems_of(session, id, document);
        shape.document = try object_of(session.arena, document);

        return render_form(session, .unprocessable_content, shape);
    };

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        id,
    }));
}

pub fn password_link(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    var shape = try load(session, id) orelse return;
    const issued = registry.SDK.dispatch(&session.ctx, user_operations.PasswordLink, .{
        .user = id,
    }) catch |err| return admin.fail(session, err, back);

    shape.link = issued.link.path;

    try render_form(session, .ok, shape);
}

pub fn delete(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    _ = registry.SDK.dispatch(&session.ctx, user_operations.Delete, .{
        .user = id,
    }) catch |err| {
        var shape = try load(session, id) orelse return;

        const said = try reason(session, err, .delete);

        shape.problem = said orelse return admin.fail(session, err, back);

        return render_form(session, .unprocessable_content, shape);
    };

    try response.redirect(.see_other, back);
}

/// The account behind the route's id, with its custom fields and their values; answers
/// null after a not-found page otherwise.
fn load(session: *Session, id: []const u8) Error!?Shape {
    std.debug.assert(session.signed_in());
    std.debug.assert(id.len > 0);

    const in: user_operations.Get.In = .{
        .user = id,
    };
    const got = registry.SDK.dispatch(&session.ctx, user_operations.fields.Get, in) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
    const user = got.user;

    return .{
        .id = user.id,
        .name = user.display_name,
        .email = user.email,
        .roles = user.roles,
        .invited = !user.active,
        .defs = got.fields,
        // Dropped error: a document that cannot be read shows none, as before.
        .document = got.document.tree(session.arena) catch null,
    };
}

/// A reshape post (an item added to a repeater, a value removed from a list): the form
/// drawn again with the document changed, nothing saved. True when it was one.
fn reshaped(session: *Session, shape: *Shape, form: *const admin.Form) Error!bool {
    std.debug.assert(session.signed_in());
    std.debug.assert(form.len <= admin.form_pairs_max);

    const verb = form.text("reshape") orelse return false;
    const form_defs = try editor.varied(session, shape.defs, .{});
    const posted = fields.decode.value_of(
        session.arena,
        admin.kinds_of(session),
        session.zone.rule,
        form_defs,
        form,
    ) catch {
        try admin.fail(session, error.Invalid, back);

        return true;
    };

    shape.document = fields.reshape.apply(session.arena, form_defs, posted, verb, form) catch {
        try admin.fail(session, error.Invalid, back);

        return true;
    };

    try render_form(session, .ok, shape.*);

    return true;
}

/// Why the values were refused, by path, from the validate operation.
fn problems_of(session: *Session, id: []const u8, document: Json) Error![]const Problem {
    std.debug.assert(id.len > 0);
    std.debug.assert(document.bytes.len > 0);

    const checked = registry.SDK.dispatch(&session.ctx, user_operations.Validate, .{
        .user = id,
        .document = document,
    }) catch return &.{};
    const problems = try session.arena.alloc(Problem, checked.problems.len);

    for (checked.problems, problems) |problem, *out| {
        out.* = .{
            .code = problem.path,
            .text = problem.message,
        };
    }

    return problems;
}

/// The document as a tree read over its bytes; null when it is not an object.
fn object_of(arena: std.mem.Allocator, document: Json) error{OutOfMemory}!?Value {
    std.debug.assert(document.bytes.len > 0);

    const tree = try document.tree(arena);

    return if (tree == .object) tree else null;
}

/// The custom field rows: the account's groups as the record editor draws them.
fn field_rows(session: *Session, shape: Shape) Error!?admin.render.Node {
    std.debug.assert(session.signed_in());
    std.debug.assert(shape.defs.len <= model.field.fields_max);

    if (shape.id.len == 0 or shape.defs.len == 0) {
        return null;
    }

    const def = model.content_type.Def{
        .handle = "user",
        .name = "User",
        .kind = .component,
        .title_field = "",
        .fields = shape.defs,
    };
    const clock = session.zone;
    const context: fields.Context = .{
        .arena = session.arena,
        .session = session,
        .users = try editor.user_options(session, def.fields),
        .referenced = try editor.referenced_of(session, def, shape.document),
        .types = try editor.types_of(session, def),
        .terms = try editor.terms_of(session, def),
        .slug_prefix = "",
        .files = try fields.media.files_of(session, def.fields, shape.document),
        .zone_name = clock.name,
        .zone_rule = clock.rule,
    };
    const form_defs = try editor.varied(session, shape.defs, .{
        .document = shape.document,
    });
    const rows = try fields.rows_of(context, form_defs, shape.document);

    return try admin.render.view(session.arena, views.RecordFields, .{
        .fields = rows,
    });
}

fn render_form(session: *Session, status: admin.Status, shape: Shape) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(shape.id.len == 0 or shape.email.len > 0);

    const arena = session.arena;
    const is_new = shape.id.len == 0;
    const me = session.ctx.caller.user_id() orelse "";
    const own = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, shape.id });
    const mine = !is_new and std.mem.eql(u8, shape.id, me);

    try admin.screen(session, status, views.UserForm, .{
        .title = if (is_new) try session.translated("New user", .{}) else shape.name,
        .action = if (is_new) back ++ "/create" else try std.mem.concat(arena, u8, &.{
            own,
            "/update",
        }),
        .is_new = is_new,
        .is_me = mine,
        .name = shape.name,
        .email = shape.email,
        .roles = try choices_of(session, shape.roles),
        .invited = shape.invited,
        .link = shape.link,
        .link_action = try std.mem.concat(arena, u8, &.{ own, "/password-link" }),
        .delete_action = try std.mem.concat(arena, u8, &.{ own, "/delete" }),
        .problem = shape.problem,
        .fields = try field_rows(session, shape),
        .languages = try editor.languages_of(views.UserForm.LanguagesItem, session),
        .problems = shape.problems,
        .identities = if (mine) try identities_of(session, me) else &.{},
        .browser_keys = if (mine) try browser_keys_of(session, own) else &.{},
        .connect = if (mine) try connect_of(session, own) else &.{},
    }, .{});
}

/// Your browsers' keys for end-to-end vaults, each with where to forget it.
fn browser_keys_of(
    session: *Session,
    own: []const u8,
) Error![]const views.UserForm.Browser_keysItem {
    std.debug.assert(own.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const vault_people = @import("../../operations/vault_people.zig");
    const mine = registry.SDK.dispatch(&session.ctx, vault_people.MyKey, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    };
    const kept = store.person_keys.of(
        session.ctx.db,
        arena,
        session.ctx.caller.user_id().?,
    ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    const items = try arena.alloc(views.UserForm.Browser_keysItem, mine.keys.len);

    for (mine.keys, items) |key, *item| {
        const made = for (kept) |one| {
            if (std.mem.eql(u8, one.key_id, key.key)) break one.created_at;
        } else 0;

        item.* = .{
            .label = try session.translated("Key {id}", .{
                .values = &.{.{
                    .name = "id",
                    .value = key.key[0..@min(key.key.len, 8)],
                }},
            }),
            .detail = try session.translated("Made {when}", .{
                .values = &.{.{
                    .name = "when",
                    .value = admin.time_text(arena, session.local_ms(made)),
                }},
            }),
            .action = try std.fmt.allocPrint(arena, "{s}/vault-keys/{s}/forget", .{
                own,
                key.key,
            }),
        };
    }

    return items;
}

/// Forgets one of your browsers' keys, from your own page.
pub fn forget_key(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    const key = try admin.param(session, "key", back) orelse return;
    const me = session.ctx.caller.user_id() orelse "";

    // Only your own: someone else's browsers are theirs to forget.
    if (!std.mem.eql(u8, id, me)) {
        return admin.fail(session, error.Denied, back);
    }

    const vault_people = @import("../../operations/vault_people.zig");

    _ = registry.SDK.dispatch(&session.ctx, vault_people.ForgetMyKey, .{
        .key = key,
    }) catch |err| return admin.fail(session, err, back);

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        id,
    }));
}

/// Your account's linked identities, by provider label: a passkey by its id, the rest by
/// their email.
fn identities_of(session: *Session, me: []const u8) Error![]const views.UserForm.IdentitiesItem {
    std.debug.assert(me.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    var system = session.ctx;

    system.caller = .system;

    const listed = registry.SDK.dispatch(&system, identity_operations.List, .{
        .user = me,
    }) catch return &.{};
    const declared = identity_operations.providers.all(&system) catch &.{};
    const items = try arena.alloc(views.UserForm.IdentitiesItem, listed.identities.len);

    for (listed.identities, items) |identity, *item| {
        const found = sign_in_model.find(declared, identity.provider);

        item.* = .{
            .label = if (found) |provider| provider.label else identity.provider,
            .detail = identity.email orelse identity.id,
        };
    }

    return items;
}

/// The providers your account can add, sent back to this page: a redirect (GitHub) or a
/// passkey. Asking for an email adds nothing to an account that has one.
fn connect_of(session: *Session, own: []const u8) Error![]const views.UserForm.ConnectItem {
    std.debug.assert(own.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const offered = identity_operations.providers.offered(&session.ctx) catch return &.{};
    var items: std.ArrayList(views.UserForm.ConnectItem) = .empty;

    for (offered) |provider| {
        const adds = std.mem.eql(u8, provider.way, "redirect") or
            std.mem.eql(u8, provider.way, "browser");

        if (!adds) {
            continue;
        }

        try items.append(arena, .{
            .label = provider.label,
            .href = try std.fmt.allocPrint(arena, "{s}?next={s}", .{ provider.path, own }),
            .way = provider.way,
        });
    }

    return items.items;
}

const Verb = enum { create, update, delete };

/// What a refused write is told in the form's own words; null for what is not the
/// form's fault.
fn reason(session: *const Session, err: anyerror, verb: Verb) Error!?[]const u8 {
    std.debug.assert(@errorName(err).len > 0);
    std.debug.assert(@typeInfo(Verb).@"enum".field_names.len == 3);

    return switch (err) {
        error.Invalid => switch (verb) {
            .create => "the name or the email is not valid, no role is ticked, or the " ++
                "password is shorter than 8 characters",
            .update => try session.translated("the name is not valid, or no role is ticked", .{}),
            .delete => try session.translated("you cannot delete yourself", .{}),
        },
        error.Conflict => switch (verb) {
            .create => try session.translated("an account with that email already exists", .{}),
            .update => try session.translated("the last admin must stay an admin", .{}),
            .delete => try session.translated("the last admin cannot be deleted", .{}),
        },
        else => null,
    };
}

/// Every role the project has, in the order they were made; none when they cannot be read.
fn roles_in(session: *Session) Error![]const role_operations.Listed {
    std.debug.assert(session.signed_in());
    std.debug.assert(model.role.roles_max > 0);

    const listed = registry.SDK.dispatch(&session.ctx, role_operations.List, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => &.{},
        };
    };

    return listed.roles;
}

/// The roles ticked on the form, each once, in the order the project made them.
fn roles_of(session: *Session, form: *const admin.Form) Error![]const []const u8 {
    std.debug.assert(form.len <= admin.form_pairs_max);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    var ticked: std.ArrayList([]const u8) = .empty;

    for (try roles_in(session)) |role| {
        for (form.pairs[0..form.len]) |pair| {
            if (std.mem.eql(u8, pair.name, "roles") and std.mem.eql(u8, pair.value, role.name)) {
                ticked.append(arena, role.name) catch return error.OutOfMemory;

                break;
            }
        }
    }

    return ticked.items;
}

/// Every role the project has, ticked when the account holds it.
fn choices_of(
    session: *Session,
    held: []const []const u8,
) Error![]const views.UserForm.RolesItem {
    std.debug.assert(held.len <= model.role.user_roles_max);
    std.debug.assert(session.signed_in());

    const roles = try roles_in(session);
    const choices = session.arena.alloc(views.UserForm.RolesItem, roles.len) catch
        return error.OutOfMemory;

    for (roles, choices) |role, *choice| {
        choice.* = .{
            .name = role.name,
            .label = role.label,
            .description = role.description,
            .checked = contains(held, role.name),
        };
    }

    return choices;
}

/// The roles' labels, comma-separated; a name no role has any more shows as is.
fn labels_of(
    arena: std.mem.Allocator,
    roles: []const role_operations.Listed,
    held: []const []const u8,
) Error![]const u8 {
    std.debug.assert(held.len <= model.role.user_roles_max);
    std.debug.assert(roles.len <= model.role.roles_max);

    var text: std.ArrayList(u8) = .empty;

    for (held, 0..) |name, index| {
        const label = for (roles) |role| {
            if (std.mem.eql(u8, role.name, name)) {
                break role.label;
            }
        } else name;

        if (index > 0) {
            text.appendSlice(arena, ", ") catch return error.OutOfMemory;
        }

        text.appendSlice(arena, label) catch return error.OutOfMemory;
    }

    return text.items;
}

fn contains(names: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);
    std.debug.assert(names.len <= model.role.user_roles_max);

    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) {
            return true;
        }
    }

    return false;
}

test "users under settings: invite by link, rename, reissue, delete; the rail signs out" {
    const sdk = @import("../../sdk.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    _ = try flow.call("POST", "/admin/setup", setup_body);

    const door = try flow.call("GET", "/admin/settings", "");
    try std.testing.expectEqualStrings("/admin/settings/system", door.header("Location").?);
    const system_page = try flow.call("GET", "/admin/settings/system", "");
    try std.testing.expectEqual(.ok, system_page.status);
    try std.testing.expect(std.mem.indexOf(u8, system_page.body, "Europe/Warsaw") != null);
    const users_link = "href=\"" ++ back ++ "\"";
    try std.testing.expect(std.mem.indexOf(u8, system_page.body, users_link) != null);

    const listed = try flow.call("GET", back, "");
    try std.testing.expectEqual(.ok, listed.status);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "ada@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "(you)") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "data-part=\"account\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "action=\"/admin/logout\"") != null);
    const csrf = flow.csrf_of(listed.body);

    const invite = try std.fmt.allocPrint(
        arena,
        "csrf={s}&display_name=Writer&email=writer%40example.com&roles=editor&password=",
        .{csrf},
    );
    const invited = try flow.call("POST", back ++ "/create", invite);
    try std.testing.expectEqual(.ok, invited.status);
    const link_prefix = "/admin/welcome?token=";
    try std.testing.expect(std.mem.indexOf(u8, invited.body, link_prefix) != null);
    const own_action = "action=\"" ++ back ++ "/";
    const own_start = std.mem.indexOf(u8, invited.body, own_action).? + own_action.len;
    const own_id = invited.body[own_start..][0..24];
    const own = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, own_id });
    const twice = try flow.call("POST", back ++ "/create", invite);
    try std.testing.expectEqual(.unprocessable_content, twice.status);
    try std.testing.expect(std.mem.indexOf(u8, twice.body, "already exists") != null);

    const page = try flow.call("GET", own, "");
    try std.testing.expectEqual(.ok, page.status);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "value=\"Writer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "New set-password link") != null);
    const rename = try std.fmt.allocPrint(arena, "csrf={s}&display_name=Author&roles=admin", .{
        csrf,
    });
    const update_path = try std.mem.concat(arena, u8, &.{ own, "/update" });
    const renamed = try flow.call("POST", update_path, rename);
    try std.testing.expectEqualStrings(own, renamed.header("Location").?);
    const after = try flow.call("GET", back, "");
    try std.testing.expect(std.mem.indexOf(u8, after.body, ">Author</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, after.body, "Invited") != null);

    const only_csrf = try std.fmt.allocPrint(arena, "csrf={s}", .{csrf});
    const link_path = try std.mem.concat(arena, u8, &.{ own, "/password-link" });
    const reissued = try flow.call("POST", link_path, only_csrf);
    try std.testing.expectEqual(.ok, reissued.status);
    try std.testing.expect(std.mem.indexOf(u8, reissued.body, "?token=") != null);

    const rows = listed.body[std.mem.indexOf(u8, listed.body, "<tbody").?..];
    const row_link = "href=\"" ++ back ++ "/";
    const me_start = std.mem.indexOf(u8, rows, row_link).? + row_link.len;
    const me = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, rows[me_start..][0..24] });
    const self_path = try std.mem.concat(arena, u8, &.{ me, "/delete" });
    const self_delete = try flow.call("POST", self_path, only_csrf);
    try std.testing.expectEqual(.unprocessable_content, self_delete.status);
    try std.testing.expect(std.mem.indexOf(u8, self_delete.body, "cannot delete yourself") != null);

    const group = try std.fmt.allocPrint(
        arena,
        "csrf={s}&name=Basic&handle=basic&active=on&" ++
            "location.0.0.field=destination&location.0.0.value=user",
        .{csrf},
    );
    _ = try flow.call("POST", "/admin/custom-fields/create", group);
    const bio = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=email&name=mail&label=Mail&next=finish",
        .{csrf},
    );
    _ = try flow.call("POST", "/admin/custom-fields/basic/fields/create", bio);
    const with_fields = try flow.call("GET", own, "");
    const rows_part = "data-part=\"user-fields\"";
    try std.testing.expect(std.mem.indexOf(u8, with_fields.body, rows_part) != null);
    try std.testing.expect(std.mem.indexOf(u8, with_fields.body, "name=\"basic.mail\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_fields.body, ">Basic<") != null);
    const filled = try std.fmt.allocPrint(
        arena,
        "csrf={s}&display_name=Author&roles=admin&basic.mail=ada%40example.org",
        .{csrf},
    );
    const saved = try flow.call("POST", update_path, filled);
    try std.testing.expectEqualStrings(own, saved.header("Location").?);
    const shown = try flow.call("GET", own, "");
    try std.testing.expect(std.mem.indexOf(u8, shown.body, "value=\"ada@example.org\"") != null);
    const blank_bio = try std.fmt.allocPrint(
        arena,
        "csrf={s}&display_name=Author&roles=admin&basic.mail=nope",
        .{csrf},
    );
    const refused_bio = try flow.call("POST", update_path, blank_bio);
    try std.testing.expectEqual(.unprocessable_content, refused_bio.status);
    try std.testing.expect(std.mem.indexOf(u8, refused_bio.body, "basic.mail") != null);
    const kept = try flow.call("GET", own, "");
    try std.testing.expect(std.mem.indexOf(u8, kept.body, "value=\"ada@example.org\"") != null);

    const delete_path = try std.mem.concat(arena, u8, &.{ own, "/delete" });
    const deleted = try flow.call("POST", delete_path, only_csrf);
    try std.testing.expectEqualStrings(back, deleted.header("Location").?);
    const gone = try flow.call("GET", back, "");
    try std.testing.expect(std.mem.indexOf(u8, gone.body, "writer@example.com") == null);
}

test {
    _ = @import("users_guard.zig");
}
