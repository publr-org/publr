//! Going from one copy of the site to another, signed in: the copy left asks the one
//! entered, with its operator key, for a one-time sign-in link (`handoff`), and the browser
//! opens it there: core's callback for the `branch` sign-in provider, which turns it into
//! that copy's own session. And what the live server asks of a copy's (`stop`, `sign_out`)
//! and what a copy asks of the live server (`wake`), each an operator command behind the
//! server's key.
const std = @import("std");
const route = @import("../../sdk/plugin/route.zig");
const sdk = @import("../../sdk.zig");
const identity = @import("../../publr/operations/identity.zig");
const sign_in = @import("../../publr/operations/sign_in.zig");
const branch = @import("../../operations/branch.zig");
const host_of = @import("../../sdk/plugin/context.zig").host_of;
const process = @import("process.zig");
const place = @import("place.zig");
const people = @import("people.zig");
const actions = @import("actions.zig");
const state = @import("state.zig");
const Host = @import("host.zig").Host;
const asked_again = @import("../asked_again.zig");

const Request = route.Request;
const Response = route.Response;
const Context = route.Context;
const HttpError = route.Error;

/// The operator commands at `/_publr/branch/<name>`, core's own.
pub const operator_commands = [_]route.DeclaredCommand{
    .{
        .owner = "",
        .path = process.stop_route,
        .handler = &stop,
    },
    .{
        .owner = "",
        .path = process.handoff_route,
        .handler = &handoff,
    },
    .{
        .owner = "",
        .path = process.wake_route,
        .handler = &wake,
    },
    .{
        .owner = "",
        .path = process.sign_out_route,
        .handler = &sign_out,
    },
};

/// `POST /_publr/branch/stop`: this server asked to stop by the CLI next to it, or by the
/// copy that manages it; it drains and exits after answering.
fn stop(request: *Request, response: *Response, ctx: *Context) HttpError!void {
    std.debug.assert(request.path().len > 0);

    ctx.stop_serving();

    try response.json(.ok, .{
        .stopping = true,
    });
}

/// `POST /_publr/branch/handoff`: another copy of this site on this machine, holding this
/// server's key, asks for a one-time link that signs an account in here. Production's
/// people are taken first, so someone added after the copy was made has an account here.
fn handoff(request: *Request, response: *Response, ctx: *Context) HttpError!void {
    std.debug.assert(request.path().len > 0);

    const host = state.of_context(ctx) orelse return response.text(.not_found, "Not Found");
    const Asked = struct {
        email: []const u8,
    };
    // JSON at the edge: the handoff request another copy's server posts over HTTP.
    const asked = std.json.parseFromSliceLeaky(Asked, ctx.arena(), request.body(), .{}) catch {
        return response.text(.bad_request, "Bad Request");
    };

    take_people(host, ctx);

    const system = try ctx.system();
    const made = system.call(identity.SignInLink, .{
        .provider = branch.provider_name,
        .value = asked.email,
    }) catch {
        return response.text(.bad_request, "Bad Request");
    };

    std.debug.assert(made.code.len > 0);

    try response.json(.ok, .{
        .token = made.code,
    });
}

/// The person handed over is found here by email: a copy takes production's accounts first,
/// so someone added to the site after the copy was made (or pushed from a computer that
/// never had them) signs in like everyone else. Best effort: without it the sign-in is
/// refused.
fn take_people(host: *Host, ctx: *Context) void {
    std.debug.assert(host.root_len > 0);

    const db_path = ctx.db_path();

    if (db_path.len == 0) {
        return;
    }

    const production = host.locate(ctx.arena(), place.production) catch |err| {
        return std.log.warn("branches: finding production: {t}", .{err});
    } orelse return;

    if (std.mem.eql(u8, production.db_path, db_path)) {
        return;
    }

    people.bring(host.databases, ctx.arena(), db_path, production.db_path) catch |err| {
        std.log.warn("branches: taking production's people: {t}", .{err});
    };
}

/// `POST /_publr/branch/wake` with `{"name"}`: the live server, asked for a copy that is not
/// running, starts it (making room first) and answers once it listens, asked again meanwhile
/// without the server waiting. A copy that is not there is a 404.
fn wake(request: *Request, response: *Response, ctx: *Context) HttpError!void {
    std.debug.assert(request.path().len > 0);

    const host = state.of_context(ctx) orelse return response.text(.not_found, "Not Found");
    const Asked = struct {
        name: []const u8,
    };
    // JSON at the edge: the wake request posted to `/_publr/branch/wake` over HTTP.
    const asked = std.json.parseFromSliceLeaky(Asked, ctx.arena(), request.body(), .{}) catch {
        return response.text(.bad_request, "Bad Request");
    };
    const live = branch.live_of(host_of(try ctx.system()).inner) catch {
        return response.text(.service_unavailable, "Service Unavailable");
    };
    const entry = actions.open(host, ctx.arena(), asked.name, live, false) catch |err| {
        // On its way: asked again in a moment, the server answering everyone else meanwhile.
        if (err == error.BeingMade and try asked_again.again(@ptrCast(@alignCast(ctx)))) {
            return;
        }

        return switch (err) {
            error.NotFound => response.text(.not_found, "Not Found"),
            else => response.text(.service_unavailable, "Service Unavailable"),
        };
    };

    try response.json(.ok, .{
        .address = entry.address,
    });
}

/// `POST /_publr/branch/sign_out` with `{"email"}`: the live server, signed out of, asks
/// this copy to end every session of that account here, as one sign-in covers every copy.
fn sign_out(request: *Request, response: *Response, ctx: *Context) HttpError!void {
    std.debug.assert(request.path().len > 0);

    const Asked = struct {
        email: []const u8,
    };
    // JSON at the edge: the sign-out request the live server posts over HTTP.
    const asked = std.json.parseFromSliceLeaky(Asked, ctx.arena(), request.body(), .{}) catch {
        return response.text(.bad_request, "Bad Request");
    };
    const system = try ctx.system();
    const answer = system.call(sign_in.EndSessions, .{
        .email = asked.email,
    }) catch |err| switch (err) {
        error.NotFound => sign_in.EndSessions.Out{
            .ended = 0,
        },
        else => return response.text(.service_unavailable, "Service Unavailable"),
    };

    try response.json(.ok, .{
        .ended = answer.ended,
    });
}

/// On a copy, someone who must sign in is signed in by the live copy, as the account they
/// use there: one sign-in for every copy. Null on the live copy itself, and when it cannot
/// be found.
pub fn sign_in_at(ctx: *sdk.Ctx, wanted: []const u8) !?[]const u8 {
    std.debug.assert(ctx.caller.user_id() == null);

    const host = state.of_ctx(ctx) orelse return null;
    const arena = ctx.arena;
    const live = try branch.live_of(ctx);

    if (std.mem.eql(u8, live, host.current_name())) {
        return null;
    }

    // The live copy's admin: where a host keeps it apart, else beside the site where
    // something in front routes copies by name, else the site's admin as the server that
    // started this copy said, else on this machine at the live server's own port.
    const passed_on = if (host.addresses.known()) host.addresses.admin else null;
    const root = process.project_admin() orelse process.project_address(arena) orelse
        passed_on orelse try live_on_this_machine(host, arena, live) orelse return null;

    std.debug.assert(root.len > 0);

    // The page asked for here, opened once the live copy has signed them in.
    const back = if (branch.local_path(wanted)) wanted else "/admin";

    return try std.fmt.allocPrint(arena, "{s}{s}?name={s}&return={s}", .{
        root,
        process.vouch_path,
        host.current_name(),
        try branch.escaped(arena, back),
    });
}

fn live_on_this_machine(host: *Host, arena: std.mem.Allocator, live: []const u8) !?[]const u8 {
    std.debug.assert(host.current_len > 0);

    const found = try host.locate(arena, live) orelse return null;
    const port = try process.running(host.io, arena, found.db_path) orelse return null;

    return try process.local_admin(arena, port);
}
