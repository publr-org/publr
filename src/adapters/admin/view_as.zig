//! View as: the admin as a role or a person sees it, read only. Whoever chooses sees no more
//! than they could before: an administrator may view as anyone; anyone else only as roles
//! they hold themselves. The choice is kept in a cookie for the admin and stopped from the
//! bar over every page; reads are judged as the one viewed as (their roles, the fields they
//! see), and nothing is written while it lasts.
const std = @import("std");
const admin = @import("../admin.zig");
const identity_module = @import("../rest/identity.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const Reader = model.access.Reader;

pub const back = "/admin/view-as";
pub const cookie_name = "publr_admin_view_as";
pub const routes_count: u32 = 3;
const people_max: u32 = 50;
const day_s: u32 = 24 * 60 * 60;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &page);
    router.post(back, &choose);
    router.post(back ++ "/stop", &stop);
}

/// Who the admin is viewed as, as the cookie names them: `role:<name>` or `person:<id>`.
pub const Viewed = struct {
    who: []const u8,
    label: []const u8,
    reader: Reader,
};

/// The one viewed as, when the cookie names one the signed-in person may view as.
pub fn of(session: *const Session) ?Viewed {
    std.debug.assert(session.ctx.now_ms > 0);

    if (session.ctx.caller != .user) {
        return null;
    }

    const header = session.request.header("cookie") orelse return null;
    const value = identity_module.cookie_value(header, cookie_name) orelse return null;

    return viewed_of(session, value);
}

fn viewed_of(session: *const Session, value: []const u8) ?Viewed {
    std.debug.assert(session.ctx.caller == .user);

    const who = model.access.Who.parse(value) orelse return null;
    const arena = session.arena;
    const viewed: Viewed = switch (who) {
        .role => |name| blk: {
            const row = store.roles.get(session.ctx.db, arena, name) catch null;
            const found = row orelse return null;

            break :blk .{
                .who = value,
                .label = found.label,
                .reader = .{
                    .user_id = "view_as",
                    .roles = arena.dupe([]const u8, &.{found.name}) catch return null,
                },
            };
        },
        .person => |id| blk: {
            const found = store.users.find_by_id(session.ctx.db, arena, id) catch null;
            const account = (found orelse return null).user;

            break :blk .{
                .who = value,
                .label = if (account.display_name.len > 0)
                    account.display_name
                else
                    account.email,
                .reader = .{
                    .user_id = account.id,
                    .roles = account.roles,
                },
            };
        },
        else => return null,
    };

    if (!may_view_as(session.ctx.caller, viewed.reader.roles)) {
        return null;
    }

    return viewed;
}

/// Whether the caller may view the admin as someone holding `roles`: administrators alone,
/// as anyone. Viewing as another administrator keeps them one, so `of` still finds whom.
fn may_view_as(caller: @import("../../sdk/caller.zig").Caller, roles: []const []const u8) bool {
    std.debug.assert(caller == .user);
    std.debug.assert(roles.len <= model.role.user_roles_max);

    return caller.holds(model.role.admin);
}

/// Narrows the session to the one viewed as: their account and roles, nothing written. The
/// fields they see follow from their roles (`operations/document/visibility.zig`).
pub fn apply(session: *Session) void {
    std.debug.assert(session.ctx.now_ms > 0);

    const viewed = of(session) orelse return;

    session.viewing_as = viewed.label;
    session.ctx.read_only = true;

    switch (session.ctx.caller) {
        .user => |*user| {
            user.roles = viewed.reader.roles;

            if (!std.mem.eql(u8, viewed.reader.user_id, "view_as")) {
                user.id = viewed.reader.user_id;
            }
        },
        else => unreachable,
    }
}

/// `GET /admin/view-as`: the roles and people the admin can be viewed as.
pub fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const arena = session.arena;

    // Administrators alone, and not while viewing as someone.
    if (!session.ctx.caller.holds(model.role.admin) or session.ctx.read_only) {
        return admin.fail(&session, error.Denied, "/admin");
    }

    const roles = store.roles.list(session.ctx.db, arena) catch |err| {
        return admin.fail(&session, err, "/admin");
    };
    const people = store.users.page(session.ctx.db, arena, .{
        .limit = people_max,
    }) catch |err| return admin.fail(&session, err, "/admin");
    var choices: std.ArrayList(admin.views.ViewAsPage.ChoicesItem) = .empty;
    const own = session.ctx.caller.user_id() orelse "";

    for (roles) |row| {
        if (may_view_as(session.ctx.caller, &.{row.name})) {
            choices.append(arena, .{
                .who = try std.fmt.allocPrint(arena, "role:{s}", .{row.name}),
                .label = row.label,
                .kind = try session.translated("Role", .{}),
            }) catch return error.OutOfMemory;
        }
    }

    for (people) |account| {
        if (std.mem.eql(u8, account.id, own) or !may_view_as(session.ctx.caller, account.roles)) {
            continue;
        }

        choices.append(arena, .{
            .who = try std.fmt.allocPrint(arena, "person:{s}", .{account.id}),
            .label = if (account.display_name.len > 0) account.display_name else account.email,
            .kind = try session.translated("Person", .{}),
        }) catch return error.OutOfMemory;
    }

    try admin.screen(&session, .ok, admin.views.ViewAsPage, .{
        .csrf = session.csrf_token(),
        .action = back,
        .choices = choices.items,
    }, .{});
}

/// `POST /admin/view-as`: the admin viewed as `who` from here on, starting at its home.
pub fn choose(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const who = post.form.get("who") orelse "";

    if (session.ctx.read_only or viewed_of(session, who) == null) {
        return admin.fail(session, error.Denied, back);
    }

    const cookie = try std.fmt.allocPrint(session.arena, "{s}={s}; Path=/admin; HttpOnly; " ++
        "SameSite=Lax; Max-Age={d}{s}", .{
        cookie_name,
        who,
        day_s,
        identity_module.secure_suffix(request),
    });

    try response.set_header("Set-Cookie", cookie);
    try response.redirect(.see_other, "/admin");
}

/// `POST /admin/view-as/stop`: the admin as the person themselves again.
pub fn stop(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, "/admin") orelse return;
    const session = &post.session;
    const cookie = try std.fmt.allocPrint(session.arena, "{s}=; Path=/admin; HttpOnly; " ++
        "SameSite=Lax; Max-Age=0{s}", .{ cookie_name, identity_module.secure_suffix(request) });

    try response.set_header("Set-Cookie", cookie);
    try response.redirect(.see_other, back);
}
