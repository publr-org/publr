//! Opening a session signed in: `/admin/branches/switch/<name>` signs you in to one and opens
//! a page there (Build's Preview), and the live copy signs someone in to one of its copies
//! (`vouch`).
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const branch = @import("../../operations/branch.zig");
const process = @import("../../server/branches/process.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;

/// Where a refusal is said: Build, which lists the sessions.
pub const back = "/admin/build";

/// Opening a session, and the live copy signing someone in to one.
pub const routes_count: u32 = 2;

pub fn register(router: anytype) void {
    const before = router.routes_len;

    router.get("/admin/branches/switch/:name", &switch_to);
    router.get(process.vouch_path, &vouch);

    std.debug.assert(router.routes_len == before + routes_count);
}

/// `/admin/branches/switch/<name>?path=`: the one-time address that signs you in there,
/// followed at once, opening `path` there (its admin when none is named).
fn switch_to(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const answer = registry.SDK.dispatch(&session.ctx, branch.Switch, .{
        .name = name,
        .path = admin.query_param(&session, "path") orelse "/admin",
    }) catch |err| {
        // A copy at rest is starting: this request again in a moment, by itself.
        if (try admin.waits_for_copy(&session, ctx, err)) {
            return;
        }

        return admin.fail(&session, err, back);
    };

    std.debug.assert(answer.url.len > 0);

    try response.redirect(.see_other, answer.url);
}

/// `/auth/branch/vouch?name=<copy>&return=<page>`: the live server, asked by one of its
/// copies to sign someone in there, switches them to it signed in as here, on the page they
/// asked for. Someone signed in nowhere signs in here first.
fn vouch(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = admin.query_param(&session, "name") orelse "";
    const wanted = admin.query_param(&session, "return") orelse "/admin";
    const answer = registry.SDK.dispatch(&session.ctx, branch.Switch, .{
        .name = name,
        .path = if (branch.local_path(wanted)) wanted else "/admin",
    }) catch |err| {
        if (try admin.waits_for_copy(&session, ctx, err)) {
            return;
        }

        return admin.fail(&session, err, "/admin");
    };

    std.debug.assert(answer.url.len > 0);

    try response.set_header("Cache-Control", "no-store");
    try response.redirect(.see_other, answer.url);
}
