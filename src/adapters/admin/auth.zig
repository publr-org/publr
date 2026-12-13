const std = @import("std");
const sdk = @import("../../sdk.zig");
const plugin_define = @import("../../sdk/plugin/bound.zig");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const project_operations = @import("../../operations/project.zig");
const sign_in_operations = @import("../../operations/sign_in.zig");
const sign_on_operations = @import("../../operations/sign_on.zig");
const identity_operations = @import("../../operations/identity.zig");
const identity_module = @import("../rest/identity.zig");
const visitor_module = @import("../apps/visitor.zig");
const rest_auth = @import("../rest/auth.zig");
const language_operations = @import("../../operations/user/language.zig");
const language_module = @import("language.zig");
const sign_in = @import("../../model/sign_in.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
/// Where a tool's steps to connect it are shown (`?tool=`).
const devices_page = @import("devices.zig").back;
const Form = admin.Form;
const views = admin.views;

/// `GET /admin`: setup or login when needed, otherwise Content. Words handed over to build
/// with (`?ask=`, `?page=`) and a kind to start from (`?kind=`) go on to Build, a tool to
/// connect (`?tool=`) to its steps on Settings › Security › Devices, through the login when
/// there is one to pass.
pub fn home(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;

    if (!try initialised(&session)) {
        return response.redirect(.see_other, "/admin/setup");
    }

    const query = request.query();
    const handed = admin.query_param(&session, "ask") != null or
        admin.query_param(&session, "kind") != null;

    if (handed) {
        const build = try std.fmt.allocPrint(session.arena, "/admin/build?{s}", .{query});

        return response.redirect(.see_other, build);
    }

    if (admin.query_param(&session, "tool") != null) {
        const steps = try std.fmt.allocPrint(session.arena, "{s}?{s}", .{ devices_page, query });

        return response.redirect(.see_other, steps);
    }

    if (!session.signed_in() or !registry.SDK.reaches_admin(&session.ctx)) {
        return response.redirect(.see_other, "/admin/login");
    }

    try response.redirect(.see_other, "/admin/content");
}

fn initialised(session: *Session) Error!bool {
    std.debug.assert(session.ctx.now_ms > 0);
    std.debug.assert(project_operations.setup_key.len > 0);

    const status = registry.SDK.dispatch(&session.ctx, project_operations.Status, .{}) catch {
        return error.OutOfMemory;
    };

    return status.initialised;
}

pub fn setup_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;

    if (try initialised(&session)) {
        return response.redirect(.see_other, "/admin/login");
    }

    // A language chosen for the site before it was set up (`publr new --language`): its
    // first account is asked in it, with no language step.
    const chosen = language_operations.site_speaks(&session.ctx) catch return error.OutOfMemory;
    const asked = admin.query_param(&session, "language") orelse chosen;

    try render_setup(&session, response, asked, null);
}

/// Setting up is two steps: the site's language, then its first account, in that language.
/// With English the only one the admin speaks, there is nothing to choose: the account at once.
fn render_setup(
    session: *Session,
    response: *Response,
    asked: []const u8,
    problem: ?[]const u8,
) Error!void {
    std.debug.assert(response.body.len == 0);
    std.debug.assert(problem == null or problem.?.len > 0);

    const arena = session.arena;
    const choices = language_operations.choices(&session.ctx) catch return error.OutOfMemory;
    const known = for (choices) |choice| {
        if (std.mem.eql(u8, choice.locale, asked)) {
            break true;
        }
    } else false;
    const language = if (known) asked else if (choices.len == 1) choices[0].locale else "";
    const signed_out = try admin.chrome.signed_out_at(arena, session.project.admin_path());
    const request = try arena.create(@TypeOf(signed_out.*));

    request.* = signed_out.*;

    // The account step speaks the language just chosen.
    if (language.len > 0) {
        const spoken = try language_module.in(session, language);

        request.admin.locale = spoken.locale;
        request.admin.messages = spoken.messages;
        request.publr_translations = spoken.translator;
        request.publr_catalogue = spoken.script;
    }

    // The browser's language first, as the welcome offers it.
    const preferred = @import("welcome.zig").preferred_of(session, choices);
    const languages = try arena.alloc(views.Setup.LanguagesItem, choices.len);
    var label: []const u8 = "";

    for (choices, languages) |choice, *shown| {
        shown.* = .{
            .locale = choice.locale,
            .label = choice.label,
            .selected = std.mem.eql(u8, choice.locale, preferred),
        };

        if (std.mem.eql(u8, choice.locale, language)) {
            label = choice.label;
        }
    }

    try admin.render.page(response, arena, request, .ok, views.Setup, .{
        .notice = problem,
        .language = language,
        .language_label = label,
        .languages = languages,
        .choosing = choices.len > 1,
    });
}

pub fn setup(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;
    const arena = ctx.arena;
    const parsed = Form.parse(arena, request.body);
    const chosen = if (parsed) |posted| posted.text("language") orelse "" else "";
    const form = parsed orelse {
        const problem = try session.translated("bad form", .{});

        return render_setup(&session, response, chosen, problem);
    };

    if (!session.guard(&form)) {
        const problem = try session.translated("cross-origin request refused", .{});

        return render_setup(&session, response, chosen, problem);
    }

    const email = form.text("email") orelse {
        const problem = try session.translated("email is required", .{});

        return render_setup(&session, response, chosen, problem);
    };
    const name = form.text("display_name") orelse {
        const problem = try session.translated("name is required", .{});

        return render_setup(&session, response, chosen, problem);
    };
    const password = form.get("password") orelse {
        const problem = try session.translated("password is required", .{});

        return render_setup(&session, response, chosen, problem);
    };

    _ = registry.SDK.dispatch(&session.ctx, project_operations.Init, .{
        .email = email,
        .display_name = name,
        .password = password,
        .language = chosen,
    }) catch |err| {
        return render_setup(&session, response, chosen, @errorName(err));
    };

    try start_session(&session, email, password, "/admin/setup", .{});
}

pub fn login_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;

    if (session.signed_in()) {
        if (registry.SDK.reaches_admin(&session.ctx)) {
            // Signed in already, as when a site's preview sends its owner here: on to the
            // page they came for.
            const wanted = admin.query_param(&session, "return") orelse "/admin/content";
            const back = if (rest_auth.local_path(wanted)) wanted else "/admin/content";

            return response.redirect(.see_other, back);
        }

        // Behind an identity-aware proxy an account with no role yet is waiting for an
        // administrator: the page says so, with no form.
        const waiting = proxy_provider(&session) catch |err| {
            return admin.fail(&session, err, "/");
        };

        if (waiting != null) {
            return proxy_waiting(&session);
        }

        // Signed in on a site only: the admin shows its plain sign-in form, giving no reason.
        return render_login(&session, null);
    }

    // Just signed out: they stay out until they choose to come back, so nothing that would
    // sign them straight in again (an issuer that knows them, a plugin's place) runs now.
    const signed_out = identity_module.signed_out_here(request);

    if (!signed_out) {
        if (try sign_in_elsewhere(&session)) |location| {
            return response.redirect(.see_other, location);
        }
    }

    // Unread, no password form is shown: a proxy may stand in front.
    const proxied = proxy_provider(&session) catch |err| return admin.fail(&session, err, "/");

    // Behind an identity-aware proxy the proxy has said who this is: straight in, unless
    // that was just refused, which the page then says.
    if (proxied) |provider| {
        return proxy_login(&session, provider);
    }

    // A site that trusts an issuer sends you there first; it sends you back signed in, or
    // with `sign_on` set when it could not, and then the form is the way in.
    if (admin.query_param(&session, "sign_on") == null and !signed_out) {
        if (try issuer_login(&session)) |location| {
            return response.redirect(.see_other, location);
        }
    }

    const declined = admin.query_param(&session, "sign_on") != null;
    const identity = admin.query_param(&session, "identity");
    const refused = identity != null;
    // The provider gave no answer in time, or an error: nothing about the account.
    const failed = refused and std.mem.eql(u8, identity.?, "failed");
    const notice: ?[]const u8 = if (declined)
        try session.translated("Sign in with your password.", .{})
    else if (failed)
        try session.translated("That sign-in didn't go through. Try again.", .{})
    else if (refused)
        try session.translated("That account could not be signed in. Try your password.", .{})
    else
        null;

    // Signed out from a site that trusts an issuer: the form, and the issuer one click away.
    if (signed_out and !declined) {
        if (try issuer_login(&session)) |location| {
            return render_login_with(&session, notice, location);
        }
    }

    try render_login(&session, notice);
}

/// Where a compiled-in plugin sends someone who must sign in, instead of the form: the
/// first that names a place. A plugin that fails is logged and passed over.
fn sign_in_elsewhere(session: *const Session) Error!?[]const u8 {
    std.debug.assert(!session.signed_in());
    comptime std.debug.assert(registry.sign_in_at.len <= 64);

    const wanted = @import("../admin.zig").query_param(session, "return") orelse "/admin";
    var own = session.ctx;

    // Core's own first: a copy of the site signs people in through the live copy.
    if (@import("../../server/branches.zig").sign_in_at(&own, wanted)) |found| {
        if (found) |location| {
            return location;
        }
    } else |err| {
        std.log.warn("branches: sign-in: {t}", .{err});
    }

    inline for (registry.sign_in_at) |Plugin| {
        var inner = session.ctx;
        var asking: @import("../../sdk/plugin/context.zig").HostApi = .{
            .inner = &inner,
        };
        const run = plugin_define.get(Plugin, "sign_in_at");
        const location = run(asking.ctx(), wanted) catch |err| blk: {
            std.log.warn("plugin {s}: sign-in: {t}", .{ Plugin.manifest.name, err });
            break :blk null;
        };

        if (location) |found| {
            return found;
        }
    }

    return null;
}

/// The login behind an identity-aware proxy: straight in through it, unless the person just
/// signed out (they stay out until they choose to come back) or it refused them (the page
/// says so). Never a password form: the proxy is the one way in.
fn proxy_login(session: *Session, provider: sign_in.Declared) Error!void {
    std.debug.assert(provider.from_request != null);
    std.debug.assert(!session.signed_in());

    const arena = session.arena;
    const path = try std.fmt.allocPrint(arena, "/auth/{s}?next={s}", .{
        sign_in.path_of(provider),
        try return_of(session),
    });
    const signed_out = identity_module.signed_out_here(session.request);
    const refused = admin.query_param(session, "identity") != null;

    if (!signed_out and !refused) {
        return session.response.redirect(.see_other, path);
    }

    const turned_away = "That account could not be signed in. Ask an administrator for access.";
    const notice: ?[]const u8 = if (refused) try session.translated(turned_away, .{}) else null;
    const request = try admin.chrome.signed_out_at(arena, session.project.admin_path());
    const buttons = try arena.alloc(views.Login.ProvidersItem, 1);

    buttons[0] = .{
        .label = provider.label,
        .icon = provider.icon,
        .href = path,
    };

    try admin.render.page(session.response, arena, request, .ok, views.Login, .{
        .notice = notice,
        .providers = buttons,
        .password = false,
        .signed_out = signed_out,
    });
}

/// Signed in behind an identity-aware proxy, with no role yet: an administrator still has to
/// give one. No form and no buttons; nothing the person can do here.
fn proxy_waiting(session: *Session) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(session.response.body.len == 0);

    const arena = session.arena;
    const request = try admin.chrome.signed_out_at(arena, session.project.admin_path());

    try admin.render.page(session.response, arena, request, .ok, views.Login, .{
        .password = false,
        .waiting = true,
    });
}

/// The sign-in provider read from the request, when one is declared and available.
fn proxy_provider(session: *const Session) sdk.Error!?sign_in.Declared {
    std.debug.assert(session.ctx.now_ms > 0);
    std.debug.assert(session.request.path().len > 0);

    return identity_module.proxy_for(session.request, session.arena, session.project);
}

/// `<issuer>/sign-on?project=<audience>&return=/admin`, when an issuer is trusted.
fn issuer_login(session: *Session) Error!?[]const u8 {
    std.debug.assert(session.ctx.now_ms > 0);

    const status = registry.SDK.dispatch(&session.ctx, sign_on_operations.Status, .{}) catch {
        return error.OutOfMemory;
    };

    if (!status.configured) {
        return null;
    }

    std.debug.assert(sign_on_operations.valid_issuer(status.issuer));

    return std.fmt.allocPrint(session.arena, "{s}/sign-on?project={s}&return={s}", .{
        status.issuer,
        status.audience,
        try return_of(session),
    }) catch error.OutOfMemory;
}

/// The page to come back to after signing in, as the login was given it (`return`),
/// encoded again for the next address; `/admin` when none, or none on this site.
pub fn return_of(session: *const Session) Error![]const u8 {
    std.debug.assert(!session.signed_in());

    const wanted = admin.query_param(session, "return") orelse return "/admin";
    const local = wanted.len > 1 and wanted[0] == '/' and wanted[1] != '/' and wanted[1] != '\\';

    if (!local) {
        return "/admin";
    }

    return admin.query_value(session.arena, wanted);
}

/// What a refused sign-in is told, whether the password was wrong or the account reaches none
/// of the admin's operations: the reason is never given.
pub const wrong_credentials = "wrong email or password";

fn render_login(session: *const Session, problem: ?[]const u8) Error!void {
    return render_login_with(session, problem, null);
}

/// The login form; with `issuer`, the issuer's sign-in first among the other ways in.
fn render_login_with(
    session: *const Session,
    problem: ?[]const u8,
    issuer: ?[]const u8,
) Error!void {
    const response = session.response;
    const arena = session.arena;
    const base = session.project.admin_path();

    std.debug.assert(response.body.len == 0);
    std.debug.assert(problem == null or problem.?.len > 0);

    var reading = session.ctx;
    const providers = identity_operations.providers;
    const offered = providers.offered(&reading) catch {
        return error.OutOfMemory;
    };
    const first: u32 = @intFromBool(issuer != null);
    const buttons = try arena.alloc(views.Login.ProvidersItem, offered.len + first);

    if (issuer) |location| {
        buttons[0] = .{
            .label = "Publr",
            .icon = "M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zm0 4a6 6 0 1 1 0 12 6 6 0 0 1 0-12z",
            .href = location,
        };
    }

    for (offered, buttons[first..]) |provider, *button| {
        button.* = .{
            .label = provider.label,
            .icon = provider.icon,
            .href = try std.fmt.allocPrint(arena, "{s}?next=/admin", .{provider.path}),
            .way = provider.way,
        };
    }

    const request = try admin.chrome.signed_out_at(arena, base);

    const action = if (coming_back(session)) |page|
        try std.fmt.allocPrint(arena, "/admin/login?return={s}", .{
            try admin.query_value(arena, page),
        })
    else
        "/admin/login";

    try admin.render.page(response, arena, request, .ok, views.Login, .{
        .notice = problem,
        .providers = buttons,
        .action = action,
    });
}

/// The page on this site the login was given to come back to (`return`), if any. The form
/// posts it back in its own address, so a failed attempt keeps it too.
fn coming_back(session: *const Session) ?[]const u8 {
    std.debug.assert(session.request.path().len > 0);

    const wanted = admin.query_param(session, "return") orelse return null;

    if (!rest_auth.local_path(wanted) or !std.mem.startsWith(u8, wanted, "/admin")) {
        return null;
    }

    return wanted;
}

pub fn login(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;
    const arena = ctx.arena;
    const form = Form.parse(arena, request.body) orelse {
        return render_login(&session, try session.translated("bad form", .{}));
    };

    if (!session.guard(&form)) {
        return render_login(&session, try session.translated("cross-origin request refused", .{}));
    }

    // Behind an identity-aware proxy no password opens a session: back to its way in.
    const proxied = proxy_provider(&session) catch |err| return admin.fail(&session, err, "/");

    if (proxied) |provider| {
        return proxy_login(&session, provider);
    }

    const email = form.text("email") orelse {
        return render_login(&session, try session.translated("email is required", .{}));
    };
    const password = form.get("password") orelse {
        return render_login(&session, try session.translated("password is required", .{}));
    };

    try start_session(&session, email, password, "/admin/login", .{});
}

pub const Started = struct {
    /// The language the person chose while signing in (the welcome screen); null: none.
    language: ?[]const u8 = null,
    /// Where to go once signed in; null: where they were heading, else the content.
    then: ?[]const u8 = null,
};

/// Sign in as the anonymous caller, set the cookie and go to the admin.
pub fn start_session(
    session: *Session,
    email: []const u8,
    password: []const u8,
    back: []const u8,
    started: Started,
) Error!void {
    std.debug.assert(email.len > 0);
    std.debug.assert(back.len > 0);

    var anonymous = identity_module.context(session.project, session.arena, .anonymous);

    // The id the person had before signing in, for the sign-in's hooks.
    anonymous.visitor = visitor_module.of(session.project, session.request) orelse "";

    const out = registry.SDK.dispatch(&anonymous, sign_in_operations.SignIn, .{
        .email = email,
        .password = password,
    }) catch |err| {
        const problem = try refusal_text(session, &anonymous, err);

        return if (std.mem.eql(u8, back, "/admin/login"))
            render_login(session, problem)
        else
            render_setup(session, session.response, "", problem);
    };
    var signed_in = anonymous;

    signed_in.caller = .{
        .user = .{
            .id = out.user_id,
            .roles = out.roles,
        },
    };

    // The admin's door: an account that may call none of its operations gets no session
    // here; the one just made is ended at once.
    if (!registry.SDK.reaches_admin(&signed_in)) {
        _ = registry.SDK.dispatch(&anonymous, sign_in_operations.SignOut, .{
            .token = out.token,
        }) catch |err| return admin.fail(session, err, back);

        // Told exactly what a wrong password is told, so the answer never confirms a password.
        const turned_back = try session.translated("wrong email or password", .{});

        return render_login(session, turned_back);
    }

    if (started.language) |language| {
        const SetLanguage = @import("../../operations/user/language.zig").SetLanguage;

        _ = registry.SDK.dispatch(&signed_in, SetLanguage, .{
            .language = language,
        }) catch |err| return admin.fail(session, err, back);
    }

    try identity_module.set_session_cookie(
        session.project,
        session.request,
        session.response,
        session.arena,
        out.token,
        out.expires_at,
        anonymous.now_ms,
    );
    try session.response.add_header(
        "Set-Cookie",
        try identity_module.signed_out_cookie(session.request, session.arena, false),
    );
    const then = started.then orelse coming_back(session) orelse "/admin/content";

    try session.response.redirect(.see_other, then);
}

/// What the login form says when signing in fails: a plugin's refusal in its own words
/// (`ctx.fail`), else that the sign-in was refused, never an error's name for a refusal.
fn refusal_text(session: *Session, signing: *const sdk.Ctx, err: anyerror) Error![]const u8 {
    std.debug.assert(signing.parent == null);
    std.debug.assert(signing.caller == .anonymous);

    return switch (err) {
        error.BadCredentials => try session.translated("wrong email or password", .{}),
        error.Failed => if (signing.failure) |failure|
            failure.message
        else
            try session.translated("This sign-in was refused.", .{}),
        error.Denied, error.Unavailable => try session.translated(
            "This sign-in was refused.",
            .{},
        ),
        else => @errorName(err),
    };
}

pub fn logout(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var session = (try Session.open(request, response, ctx)) orelse return;
    const form = Form.parse(ctx.arena, request.body) orelse Form{};

    if (session.refusal(&form)) |refused| {
        return admin.fail(&session, refused, "/admin");
    }

    if (session.identity.token) |token| {
        const sign_out = sign_in_operations.SignOut;

        session.ctx.visitor = visitor_module.of(session.project, request) orelse "";
        _ = registry.SDK.dispatch(&session.ctx, sign_out, .{
            .token = token,
        }) catch |err| {
            return admin.fail(&session, err, "/admin");
        };
    }

    try identity_module.clear_session_cookie(session.project, request, response, ctx.arena);

    // The login page would sign the person straight back in: a proxy still says who they
    // are, an issuer still knows them. They stay signed out until they choose to sign in
    // again.
    const mark = try identity_module.signed_out_cookie(request, ctx.arena, true);

    try response.add_header("Set-Cookie", mark);

    // The site's toolbar goes with the sign-in it came with.
    const location = @import("../../server/split.zig").signed_out_location(
        session.project,
        request,
        response,
        ctx.arena,
        "/admin/login",
    ) catch return error.OutOfMemory;

    try response.redirect(.see_other, location orelse "/admin/login");
}
