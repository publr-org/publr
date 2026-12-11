//! The provider steps core draws on `/auth/<provider>`: asking for an email or a number and
//! sending a link (`identity.ask`), confirming a link that came back with a click, and the
//! passkey prompt (core's own script, with the options the provider's plugin gives).
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity_operations = @import("../../operations/identity.zig");
const steps = @import("../../operations/identity/sign_in_steps.zig");
const sign_in = @import("../../model/sign_in.zig");
const identity_module = @import("identity.zig");
const http = @import("../../lib/http.zig");
const admin = @import("../admin.zig");
const flow = @import("providers.zig");
const Project = @import("../../server/project.zig").Project;

const Error = http.Error;
const Request = http.Request;
const Response = http.Response;
const Context = http.Context;
const Declared = sign_in.Declared;
const View = admin.views.SignInStep;

/// `GET /auth/<provider>` of a provider that asks first: its field.
pub fn ask_page(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    next: []const u8,
) Error!void {
    std.debug.assert(provider.ask != null);
    std.debug.assert(next.len > 0 and next[0] == '/');
    std.debug.assert(request.method() == .get or request.method() == .head);

    try response.set_header("Cache-Control", "no-store");
    try render(response, ctx, .ok, provider, .{
        .step = "ask",
        .label = provider.label,
        .action = try action_of(ctx.arena, provider, ""),
        .next = next,
        .field = @tagName(provider.ask.?.field),
        .field_label = provider.ask.?.label,
        .back = back_of(next),
    });
}

/// `POST /auth/<provider>`: what the person typed; a link sent, or the field again with what
/// was wrong.
pub fn ask(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    const arena = ctx.arena;
    const provider = try flow.offered(request, ctx) orelse return flow.unknown(response);
    const asking = provider.ask orelse return flow.unknown(response);
    const body = request.body;
    const typed = http.Form.query_param(arena, body, "value") orelse "";
    const next = flow.next_of(arena, body);

    try response.set_header("Cache-Control", "no-store");

    if (identity_module.origin_of(request) == .foreign) {
        return response.text(.forbidden, "cross-origin request refused");
    }

    const project = Project.of(ctx);
    var system = identity_module.request_context(project, request, arena, .anonymous);
    const origin = try flow.round_trip.return_url_at(arena, null, request, "/");

    system.caller = .system;

    const sent = registry.SDK.dispatch(&system, identity_operations.links.Ask, .{
        .provider = provider.name,
        .value = typed,
        .origin = origin[0 .. origin.len - 1],
        .next = next,
    }) catch |err| {
        try render(response, ctx, .bad_request, provider, .{
            .step = "ask",
            .label = provider.label,
            .problem = problem_of(err),
            .action = try action_of(arena, provider, ""),
            .next = next,
            .field = @tagName(asking.field),
            .field_label = asking.label,
            .value = typed,
            .back = back_of(next),
        });

        return;
    };

    try render(response, ctx, .ok, provider, .{
        .step = "sent",
        .label = provider.label,
        .action = "",
        .next = next,
        .value = sent.value,
        .back = back_of(next),
    });
}

/// What the page says went wrong: `throttled`, `invalid` (the field's own words) or `failed`.
fn problem_of(err: anyerror) []const u8 {
    std.debug.assert(@errorName(err).len > 0);

    return switch (err) {
        error.Throttled => "throttled",
        error.Invalid => "invalid",
        else => "failed",
    };
}

/// `GET /auth/<provider>/callback?code=` of a link someone asked for: a button that uses it.
/// Opening the link uses nothing, so a mail scanner that opens it signs nobody in.
pub fn confirm_page(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    query: []const u8,
) Error!void {
    std.debug.assert(provider.ask != null);
    std.debug.assert(request.path().len > 0);

    const arena = ctx.arena;
    const code = http.Form.query_param(arena, query, "code") orelse "";
    const next = flow.next_of(arena, query);

    try render(response, ctx, .ok, provider, .{
        .step = "confirm",
        .label = provider.label,
        .action = try action_of(arena, provider, "/callback"),
        .next = next,
        .code = code,
        .back = back_of(next),
    });
}

/// `GET /auth/<provider>` of a passkey provider: the prompt, with a fresh challenge kept in
/// the round trip's cookie. Someone signed in adds a passkey to their account; anyone else
/// signs in with one.
pub fn prompt_page(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    next: []const u8,
) Error!void {
    std.debug.assert(provider.browser != null);
    std.debug.assert(next.len > 0 and next[0] == '/');

    const arena = ctx.arena;
    const project = Project.of(ctx);
    const begun = try flow.round_trip.begin(arena, project.io, request, flow.cookie_name, next);
    const visitor = try identity_module.identify_or_answer(
        request,
        response,
        arena,
        project,
    ) orelse return;
    const origin = try flow.round_trip.return_url_at(arena, null, request, "/");
    const host = request.header("host") orelse "localhost";
    var system = identity_module.context(project, arena, .system);
    const user = visitor.caller.user_id() orelse "";
    const site_host = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];
    const asked = provider.browser.?.options;
    const prompt = steps.call(&system, provider, asked, steps.public.Challenge, .{
        .provider = provider.name,
        .challenge = begun.challenge,
        .site = site_host,
        .origin = origin[0 .. origin.len - 1],
        .user = user,
        .email = if (user.len > 0) try email_of(&system, user) else "",
    }, steps.public.Prompt) catch return response.redirect(.see_other, flow.failed_path);
    const creating = std.mem.eql(u8, prompt.mode, "create");

    try response.set_header("Set-Cookie", begun.cookie);
    try response.set_header("Cache-Control", "no-store");
    try render(response, ctx, .ok, provider, .{
        .step = "prompt",
        .label = provider.label,
        .action = try action_of(arena, provider, "/callback"),
        .next = next,
        .mode = if (creating) "create" else "get",
        .options = try options_of(arena, prompt, creating, begun.challenge, site_host),
        .script = try std.fmt.allocPrint(arena, "{s}/passkey.js", .{admin.render.assets_base}),
        .back = if (user.len > 0) next else back_of(next),
        .signed_in = user.len > 0,
    });
}

/// `POST /auth/<provider>/callback` of a passkey provider: the prompt's answer, checked by
/// the provider's `exchange` against the challenge the cookie kept.
pub fn prompted(
    request: *Request,
    response: *Response,
    ctx: *Context,
    provider: Declared,
    answer: []const u8,
) Error!void {
    std.debug.assert(provider.browser != null);
    std.debug.assert(request.method() == .post);

    const arena = ctx.arena;
    const project = Project.of(ctx);
    const cleared = try flow.round_trip.cleared(arena, request, flow.cookie_name);
    const kept = flow.round_trip.pending(request, arena, flow.cookie_name) orelse {
        return flow.refuse(response, cleared, "no sign-in cookie came back", null);
    };

    if (answer.len == 0 or answer.len > 16 << 10) {
        return flow.refuse(response, cleared, "no passkey answer came back", null);
    }

    const passkey = std.json.parseFromSliceLeaky(steps.public.Passkey, arena, answer, .{
        .ignore_unknown_fields = true,
    }) catch return flow.refuse(response, cleared, "the passkey answer is not one", null);
    var buffer: [flow.round_trip.challenge_len]u8 = undefined;
    const challenge = flow.round_trip.challenge_of(kept.verifier, &buffer);
    const visitor = try identity_module.identify_or_answer(
        request,
        response,
        arena,
        project,
    ) orelse return;
    const origin = try flow.round_trip.return_url_at(arena, null, request, "/");
    const host = request.header("host") orelse "localhost";
    const claims = try flow.exchanged(request, response, ctx, provider, cleared, .{
        .callback_url = try flow.callback_url(arena, request, provider.name),
        .code_verifier = challenge,
        .user = visitor.caller.user_id() orelse "",
        .passkey = passkey,
        .site = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len],
        .origin = origin[0 .. origin.len - 1],
    }) orelse return;

    const in = flow.input_of(provider, claims);

    try flow.settle(request, response, project, in, kept.next, cleared);
}

/// The browser's `publicKey` options, made by core from what the plugin asked: the
/// challenge, this site as the relying party, ES256, no attestation.
fn options_of(
    arena: std.mem.Allocator,
    prompt: steps.public.Prompt,
    creating: bool,
    challenge: []const u8,
    site_host: []const u8,
) Error![]const u8 {
    std.debug.assert(challenge.len > 0);
    std.debug.assert(site_host.len > 0);

    const Credential = struct {
        type: []const u8 = "public-key",
        id: []const u8,
    };
    const credentials = try arena.alloc(Credential, prompt.credentials.len);

    for (prompt.credentials, credentials) |id, *credential| {
        credential.* = .{
            .id = id,
        };
    }

    if (!creating) {
        return std.json.Stringify.valueAlloc(arena, .{
            .challenge = challenge,
            .rpId = site_host,
            .allowCredentials = credentials,
            .userVerification = "preferred",
            .timeout = 60_000,
        }, .{});
    }

    return std.json.Stringify.valueAlloc(arena, .{
        .challenge = challenge,
        .rp = .{
            .id = site_host,
            .name = site_host,
        },
        .user = .{
            .id = prompt.user_handle,
            .name = prompt.user_name,
            .displayName = prompt.user_name,
        },
        .pubKeyCredParams = .{.{
            .type = "public-key",
            .alg = -7,
        }},
        .excludeCredentials = credentials,
        .authenticatorSelection = .{
            .residentKey = "preferred",
            .userVerification = "preferred",
        },
        .attestation = "none",
        .timeout = 60_000,
    }, .{});
}

fn email_of(ctx: *sdk.Ctx, user: []const u8) Error![]const u8 {
    std.debug.assert(user.len > 0);
    std.debug.assert(ctx.caller == .system);

    const user_operations = @import("../../operations/user.zig");
    const found = registry.SDK.dispatch(ctx, user_operations.Get, .{
        .user = user,
    }) catch return "";

    return found.user.email;
}

fn render(
    response: *Response,
    ctx: *Context,
    status: http.Status,
    provider: Declared,
    props: View.Props,
) Error!void {
    std.debug.assert(provider.name.len > 0);
    std.debug.assert(props.step.len > 0);

    const project = Project.of(ctx);
    const request = try admin.chrome.signed_out_at(ctx.arena, project.admin_path());

    try admin.render.page(response, ctx.arena, request, status, View, props);
}

fn action_of(arena: std.mem.Allocator, provider: Declared, rest: []const u8) Error![]const u8 {
    std.debug.assert(provider.name.len > 0);
    std.debug.assert(rest.len <= 16);

    return std.fmt.allocPrint(arena, "/auth/{s}{s}", .{ sign_in.path_of(provider), rest });
}

/// The login a step's "Back" leads to: the admin's for an admin sign-in, else where the
/// person was heading.
fn back_of(next: []const u8) []const u8 {
    std.debug.assert(next.len > 0);

    return if (std.mem.startsWith(u8, next, "/admin")) "/admin/login" else next;
}
