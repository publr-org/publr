//! Settings › Security › Secrets: what plugins declare and what is set, with the plugins
//! using each, a value pasted for each (never shown again), and Remove.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const secret = @import("../../operations/secret.zig");
const encryption = @import("../../operations/encryption.zig");
const time = @import("../../lib/time.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/settings/security";
pub const key_back = back ++ "/key";
const secrets_back = back ++ "/secrets";
const page_size: u32 = 50;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.post(secrets_back ++ "/set", &set);
    router.get(key_back, &key_page);
    router.post(key_back ++ "/passkey", &add_passkey);
    router.post(key_back ++ "/decrypt", &decrypt);
    router.post(key_back ++ "/passkey/remove", &remove_passkey);
    router.post(key_back ++ "/disk", &back_to_disk);
    router.post(key_back ++ "/encrypt", &encrypt);
    router.post(secrets_back ++ "/:name/remove", &remove);
}

pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const saved = admin.query_param(&session, "saved") orelse "";
    const notice = if (saved.len > 0)
        try session.translated("Saved. The value will not be shown again.", .{})
    else
        "";

    try screen(&session, .ok, notice, "");
}

fn screen(
    session: *admin.Session,
    status: admin.Status,
    notice: []const u8,
    problem: []const u8,
) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(notice.len == 0 or problem.len == 0);

    const offset = admin.pager.offset_of(session);
    const listed = registry.SDK.dispatch(&session.ctx, secret.List, .{
        .offset = offset,
        .limit = page_size,
    }) catch |err| {
        return admin.fail(session, err, "/admin/settings");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Secrets.SecretsItem, listed.secrets.len);

    for (listed.secrets, rows) |item, *row| {
        const kept = std.mem.eql(u8, item.source, "kept");

        row.* = .{
            .name = item.name,
            .source = item.source,
            .used_by = try std.mem.join(arena, ", ", item.used_by),
            .remove_action = if (kept)
                try std.fmt.allocPrint(arena, "{s}/{s}/remove", .{ secrets_back, item.name })
            else
                "",
        };
    }

    const pages = try admin.pager.links(
        arena,
        back,
        offset,
        @intCast(rows.len),
        listed.total,
        page_size,
    );

    try admin.screen(session, status, views.Secrets, .{
        .secrets = rows,
        .key = listed.key,
        .key_fits = listed.key_fits,
        .range = pages.range,
        .previous_href = pages.previous_href,
        .next_href = pages.next_href,
        .notice = notice,
        .problem = problem,
    }, .{});
}

/// `POST /admin/settings/security/secrets/set`: a value for a secret, new or replacing.
pub fn set(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = std.mem.trim(u8, post.form.text("name") orelse "", " \t");
    const value = post.form.text("value") orelse "";

    const asked: secret.Set.In = .{
        .name = name,
        .value = value,
    };

    _ = registry.SDK.dispatch(&session.ctx, secret.Set, asked) catch |err| {
        const problem = if (err == error.Invalid)
            "A name is capitals, digits and underscores (STOCKS_API_KEY), and a value is not empty."
        else if (session.ctx.failure) |failure| failure.message else @errorName(err);

        return screen(session, .unprocessable_content, "", problem);
    };

    try response.redirect(.see_other, back ++ "?saved=1");
}

/// `POST /admin/settings/security/secrets/:name/remove`.
pub fn remove(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;

    _ = registry.SDK.dispatch(&session.ctx, secret.Remove, .{
        .name = name,
    }) catch |err| {
        return admin.fail(session, err, back);
    };

    try response.redirect(.see_other, back);
}

/// Settings › Security › Encryption key: whether `secret.key` is encrypted, and the passkeys
/// that open it.
pub fn key_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;

    if (!may_manage_key(&session)) {
        return admin.fail(&session, error.Forbidden, back);
    }

    const said = admin.query_param(&session, "key") orelse "";
    const notice = if (std.mem.eql(u8, said, "added"))
        try session.translated("Passkey added. It can open secret.key from now on.", .{})
    else if (std.mem.eql(u8, said, "opened"))
        try session.translated("Opened. Secrets and sensitive data can be read until " ++
            "the server stops.", .{})
    else if (std.mem.eql(u8, said, "removed"))
        try session.translated("Passkey removed. It no longer opens secret.key.", .{})
    else if (std.mem.eql(u8, said, "disk"))
        try session.translated("secret.key is no longer encrypted. The site opens on " ++
            "its own at every start.", .{})
    else
        "";

    try key_screen(&session, .ok, notice, "");
}

fn key_screen(
    session: *admin.Session,
    status: admin.Status,
    notice: []const u8,
    problem: []const u8,
) Error!void {
    std.debug.assert(session.signed_in());

    const listed = registry.SDK.dispatch(&session.ctx, secret.List, .{
        .offset = 0,
        .limit = 1,
    }) catch |err| {
        return admin.fail(session, err, back);
    };
    const arena = session.arena;
    const dir = (secret.key_dir(&session.ctx) catch null) orelse "";
    const slots = if (dir.len > 0)
        secret.site_key.slots(&session.ctx, dir) catch &.{}
    else
        &.{};
    const rows = try arena.alloc(views.SecretsKey.PasskeysItem, slots.len);

    for (slots, rows, 0..) |slot, *row, index| {
        const added = if (slot.added_at > 0)
            time.datetime_text(arena, slot.added_at) catch ""
        else
            "";

        row.* = .{
            .name = try std.fmt.allocPrint(arena, "Passkey {d}", .{index + 1}),
            .id_hint = slot.credential_id[0..@min(slot.credential_id.len, 12)],
            .added = added,
            .credential_id = slot.credential_id,
        };
    }

    try admin.screen(session, status, views.SecretsKey, .{
        .key = listed.key,
        .key_fits = listed.key_fits,
        .passkeys = rows,
        .passkeys_json = try slots_json(arena, slots),
        .script = try script_url(arena),
        .notice = notice,
        .problem = problem,
    }, .{});
}

/// What the page's script needs to ask the passkeys for their answers: each slot's
/// credential id and salt, as JSON.
pub fn slots_json(arena: std.mem.Allocator, slots: []const secret.site_key.Slot) Error![]const u8 {
    std.debug.assert(slots.len <= secret.site_key.slots_max);

    var text: std.ArrayList(u8) = .empty;

    try text.append(arena, '[');

    for (slots, 0..) |slot, index| {
        if (index > 0) try text.append(arena, ',');
        try text.print(arena, "{{\"id\":\"{s}\",\"salt\":\"{s}\"}}", .{
            slot.credential_id,
            slot.salt,
        });
    }

    try text.append(arena, ']');

    return text.items;
}

/// Only those who may list secrets manage the site's key, and never while viewing the
/// admin as someone else.
fn may_manage_key(session: *admin.Session) bool {
    std.debug.assert(session.signed_in());

    if (session.ctx.read_only) {
        return false;
    }

    _ = registry.SDK.dispatch(&session.ctx, secret.List, .{
        .offset = 0,
        .limit = 1,
    }) catch return false;

    return true;
}

fn key_failed(session: *admin.Session, err: anyerror) Error!void {
    const problem = if (session.ctx.failure) |failure| failure.message else @errorName(err);

    return key_screen(session, .unprocessable_content, "", problem);
}

/// `POST /admin/settings/security/key/passkey`: a passkey added as a way to open the key,
/// with what it answered for the salt (`credential_id`, `salt`, `prf`, base64url). The first
/// one encrypts `secret.key` in place.
pub fn add_passkey(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, key_back) orelse return;
    const session = &post.session;

    if (!may_manage_key(session)) {
        return admin.fail(session, error.Forbidden, key_back);
    }

    const credential_id = post.form.text("credential_id") orelse "";
    const salt = post.form.text("salt") orelse "";
    const prf = secret.site_key.decoded(session.arena, post.form.text("prf") orelse "") orelse "";
    const dir = (secret.key_dir(&session.ctx) catch null) orelse {
        return admin.fail(session, error.Invalid, key_back);
    };
    const key = secret.key_of(&session.ctx, .make) catch |err| return key_failed(session, err);

    secret.site_key.add(&session.ctx, dir, key.?, credential_id, salt, prf) catch |err| {
        return key_failed(session, err);
    };

    try response.redirect(.see_other, key_back ++ "?key=added");
}

/// `POST /admin/settings/security/key/decrypt`: Reveal. `encryption.decrypt` with a passkey's
/// answer (`credential_id`, `prf`), then back to the page it was asked from.
pub fn decrypt(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, key_back) orelse return;
    const session = &post.session;

    _ = registry.SDK.dispatch(&session.ctx, encryption.Decrypt, .{
        .credential_id = post.form.text("credential_id") orelse "",
        .prf = post.form.text("prf") orelse "",
    }) catch |err| {
        return admin.fail(session, err, returned(session) orelse key_back);
    };

    try response.redirect(.see_other, returned(session) orelse key_back ++ "?key=opened");
}

/// `POST /admin/settings/security/key/encrypt`: Encrypt. `encryption.encrypt`, then back to
/// the page it was asked from, its sensitive data encrypted again.
pub fn encrypt(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, key_back) orelse return;
    const session = &post.session;

    _ = registry.SDK.dispatch(&session.ctx, encryption.Encrypt, .{}) catch |err| {
        return admin.fail(session, err, returned(session) orelse key_back);
    };

    try response.redirect(.see_other, returned(session) orelse key_back);
}

/// The admin page Reveal or Encrypt was asked from (`return`), only an admin address.
fn returned(session: *admin.Session) ?[]const u8 {
    std.debug.assert(session.signed_in());

    const wanted = admin.query_param(session, "return") orelse return null;
    const safe = std.mem.startsWith(u8, wanted, "/admin/") and
        std.mem.indexOf(u8, wanted, "//") == null and
        std.mem.indexOfAny(u8, wanted, "\\\r\n") == null;

    return if (safe) wanted else null;
}

/// `POST /admin/settings/security/key/passkey/remove`: one passkey (`credential_id`) no
/// longer opens the key; never the last one.
pub fn remove_passkey(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, key_back) orelse return;
    const session = &post.session;

    if (!may_manage_key(session)) {
        return admin.fail(session, error.Forbidden, key_back);
    }

    const credential_id = post.form.text("credential_id") orelse "";
    const dir = (secret.key_dir(&session.ctx) catch null) orelse {
        return admin.fail(session, error.Invalid, key_back);
    };

    secret.site_key.remove(&session.ctx, dir, credential_id) catch |err| {
        return key_failed(session, err);
    };

    try response.redirect(.see_other, key_back ++ "?key=removed");
}

/// `POST /admin/settings/security/key/disk`: `secret.key` decrypted in place from the key in
/// memory, the passkeys no longer needed.
pub fn back_to_disk(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, key_back) orelse return;
    const session = &post.session;

    if (!may_manage_key(session)) {
        return admin.fail(session, error.Forbidden, key_back);
    }

    secret.keep_key_on_disk(&session.ctx) catch |err| {
        return key_failed(session, err);
    };

    try response.redirect(.see_other, key_back ++ "?key=disk");
}

/// The script's address with its own content's hash: the admin's assets are cached for good
/// under one version, which does not change when only this file does.
pub fn script_url(arena: std.mem.Allocator) Error![]const u8 {
    std.debug.assert(admin.render.assets_base.len > 0);

    const source = @embedFile("site-key.js");

    return std.fmt.allocPrint(arena, "{s}/site-key.js?v={x}", .{
        admin.render.assets_base,
        std.hash.Wyhash.hash(0, source),
    });
}
