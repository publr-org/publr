const std = @import("std");
const sdk = @import("../sdk.zig");
const auth = @import("../lib/auth.zig");
const identity_module = @import("rest/identity.zig");
const http = @import("../lib/http.zig");
const asked_again = @import("../server/asked_again.zig");
const Project = @import("../server/project.zig").Project;
const language_module = @import("admin/language.zig");
/// A `{name}` and its value, for `Session.tf`.
pub const Placeholder = @import("runtime").Placeholder;
const registry = @import("../server/registry.zig");
const types = @import("../operations/content_type.zig");
const users = @import("../operations/user.zig");
const top_bar = @import("admin/top_bar.zig");
pub const app_scope = @import("admin/app_scope.zig");
pub const compare = @import("admin/compare.zig");
pub const pager = @import("admin/pager.zig");
pub const auth_pages = @import("admin/auth.zig");
const settings_pages = @import("admin/settings.zig");
const activity_pages = @import("admin/activity.zig");
pub const preview_pages = @import("admin/preview.zig");
pub const record_page = @import("admin/record_page.zig");
const user_pages = @import("admin/users.zig");
const structure_pages = @import("admin/structure.zig");
const types_pages = @import("admin/types.zig");
const taxonomy_pages = @import("admin/taxonomies.zig");
const term_pages = @import("admin/terms.zig");
const field_pages = @import("admin/type_fields.zig");
const content_pages = @import("admin/content.zig");
const media_pages = @import("admin/media.zig");
const avatar_pages = @import("admin/avatar.zig");
const revision_pages = @import("admin/revisions.zig");
const record_access = @import("admin/record_access.zig");
const device_pages = @import("admin/devices.zig");
const secret_pages = @import("admin/secrets.zig");
const encryption_key_page = @import("admin/encryption_key.zig");
const security_vaults_page = @import("admin/security_vaults.zig");
const security_pages = @import("admin/security.zig");
const provider_pages = @import("admin/providers.zig");
const user_type_pages = @import("admin/user_types.zig");
const live_pages = @import("admin/live.zig");
const removal_pages = @import("admin/removals.zig");
const trash_pages = @import("admin/trash.zig");
const media_type_pages = @import("admin/media_types.zig");
const approval_pages = @import("admin/approvals.zig");
const health_pages = @import("admin/health.zig");
const rail_pages = @import("admin/rail.zig");
const design_pages = @import("admin/design.zig");
const Json = @import("../publr/operation.zig").Json;

pub const Request = http.Request;
pub const Response = http.Response;
pub const Context = http.Context;
pub const Error = http.Error;
pub const Status = http.Status;
pub const Form = http.Form;

/// A POST that may change something: a signed-in session, a parseable form, from our own
/// page (same origin, valid CSRF token). `accept` answers null after responding otherwise.
pub const Post = struct {
    session: Session,
    form: Form,
};

pub fn accept(request: *Request, response: *Response, ctx: *Context, back: []const u8) Error!?Post {
    std.debug.assert(request.method() == .post);
    std.debug.assert(back.len > 0);

    const session = try require(request, response, ctx) orelse return null;
    const form = Form.parse(ctx.arena, request.body) orelse {
        try fail(&session, error.BadForm, back);

        return null;
    };

    if (session.refusal(&form)) |refused| {
        try fail(&session, refused, back);

        return null;
    }

    return .{
        .session = session,
        .form = form,
    };
}

/// The login for someone who must sign in, with the page they asked for (`return`) when a
/// link reaches it: whatever signs them in brings them back to it.
fn login_for(session: *const Session) Error![]const u8 {
    std.debug.assert(!session.signed_in());

    const request = session.request;
    const path = request.path();

    if (request.method() != .get or std.mem.startsWith(u8, path, "/admin/login")) {
        return "/admin/login";
    }

    const query = request.query();
    const page = if (query.len > 0)
        try std.fmt.allocPrint(session.arena, "{s}?{s}", .{ path, query })
    else
        path;
    const login = try std.fmt.allocPrint(session.arena, "/admin/login?return={s}", .{
        try query_value(session.arena, page),
    });

    std.debug.assert(login.len > page.len);

    return login;
}

/// `text` as a value in an address's query: a page's own address (`/admin/content?type=post`)
/// inside `return=`, every character a path is not made of escaped.
pub fn query_value(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    std.debug.assert(text.len <= 64 << 10);

    var out: std.Io.Writer.Allocating = .init(arena);

    std.Uri.Component.percentEncode(&out.writer, text, kept_in_query) catch {
        return error.OutOfMemory;
    };

    std.debug.assert(out.written().len >= text.len);

    return out.written();
}

fn kept_in_query(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '/' or char == '-' or char == '_' or
        char == '.' or char == '~';
}

/// Some element of `html` carries `class`: every name the page writes it with.
fn has_class(html: []const u8, class: []const u8) bool {
    const book = &@import("class_merge").admin;
    const id = book.class_id(class) orelse return false;
    var rest = html;

    std.debug.assert(book.atom_starts.len == book.classes.len + 1);

    while (std.mem.indexOf(u8, rest, "class=\"")) |at| {
        const value_start = at + "class=\"".len;
        const value_end = std.mem.indexOfScalarPos(u8, rest, value_start, '"') orelse return false;
        const value = rest[value_start..value_end];
        const all = for (book.atoms_of(id)) |atom| {
            if (!has_name(value, book.atom_names[atom])) break false;
        } else true;

        if (all and (book.marker_names[id].len == 0 or has_name(value, book.marker_names[id]))) {
            return true;
        }

        rest = rest[value_end..];
    }

    return false;
}

fn has_name(value: []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    var tokens = std.mem.tokenizeScalar(u8, value, ' ');

    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, name)) return true;
    }

    return false;
}

test "a page's address survives inside return=" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "/admin/content%3Ftype%3Dpost%26app%3Dweb",
        try query_value(arena, "/admin/content?type=post&app=web"),
    );
    try std.testing.expectEqualStrings("/admin", try query_value(arena, "/admin"));
}

/// A route parameter that must be there; answers null after a not-found page otherwise.
pub fn param(session: *const Session, name: []const u8, back: []const u8) Error!?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(back.len > 0);

    return session.request.param(name) orelse {
        try fail(session, error.NotFound, back);

        return null;
    };
}

/// One query-string parameter, decoded; null when absent or empty.
pub fn query_param(session: *const Session, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(session.request.query().len <= 64 << 10);

    return Form.query_param(session.arena, session.request.query(), name);
}

pub const render = @import("../ui/render.zig");
pub const drawn = @import("../ui/drawn.zig");
pub const views = @import("views");

pub const form_pairs_max = Form.pairs_max;
pub const page_bytes_max: u32 = 4 << 20;
pub const routes_count: u32 = 178 + encryption_key_page.routes_count + assets.routes_count +
    security_pages.routes_count + security_vaults_page.routes_count +
    @import("admin/ledger.zig").routes_count +
    preview_pages.routes_count +
    removal_pages.routes_count + trash_pages.routes_count + health_pages.routes_count +
    media_type_pages.routes_count + approval_pages.routes_count +
    @import("admin/view_as.zig").routes_count +
    @import("admin/queue.zig").routes_count +
    rail_pages.routes_count + @import("admin/updates.zig").routes_count +
    provider_pages.routes_count + user_type_pages.routes_count + live_pages.routes_count +
    design_pages.routes_count + @import("admin/plugins/translations.zig").routes_count +
    @import("admin/connect.zig").routes_count + @import("admin/branches.zig").routes_count +
    @import("admin/merge.zig").routes_count + @import("admin/plugins/manage.zig").routes_count +
    @import("admin/plugins/webhooks.zig").routes_count +
    @import("admin/plugins/scripts.zig").routes_count +
    @import("admin/background_work.zig").routes_count +
    @import("admin/onboarding.zig").routes_count;
pub const assets = @import("admin/assets.zig");

const store = @import("../store.zig");
const ai_model = @import("../model/ai.zig");

/// A record's pages beside its editor: its versions and who it is open to.
fn register_record_pages(router: *http.Router) void {
    std.debug.assert(router.routes_len + 8 < router.routes.len);

    router.get("/admin/content/:id/revisions", &revision_pages.list);
    router.get("/admin/content/:id/revisions/:seq", &revision_pages.show);
    router.post("/admin/content/:id/restore", &revision_pages.restore);
    record_access.register(router);
}

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - routes_count);

    const before = router.routes_len;

    register_build(router);
    @import("admin/ai.zig").register(router);
    register_assets(router);
    register_record_pages(router);

    router.get("/admin/setup", &auth_pages.setup_page);
    router.post("/admin/setup", &auth_pages.setup);
    router.get("/admin/login", &auth_pages.login_page);
    router.post("/admin/login", &auth_pages.login);
    router.post("/admin/logout", &auth_pages.logout);
    router.get("/admin/settings", &settings_pages.show);
    router.get("/admin/settings/system", &settings_pages.system);
    router.post("/admin/settings/system", &settings_pages.save);
    router.get("/admin/health/activity", &activity_pages.show_activity);
    router.get("/admin/health/errors", &activity_pages.show_errors);

    router.get("/admin/settings/users", &user_pages.list);
    router.get("/admin/settings/users/new", &user_pages.new_page);
    router.post("/admin/settings/users/create", &user_pages.create);
    router.get("/admin/settings/users/:id", &user_pages.edit);
    router.post("/admin/settings/users/:id/update", &user_pages.update);
    router.post("/admin/settings/users/:id/password-link", &user_pages.password_link);
    router.post("/admin/settings/users/:id/delete", &user_pages.delete);
    router.get("/admin/settings/devices", &device_pages.list);
    router.post("/admin/settings/devices/:id/revoke", &device_pages.revoke);
    router.post("/admin/settings/devices/:id/access", &device_pages.update);
    router.get("/admin/settings/devices/approve", &device_pages.approve_page);
    router.post("/admin/settings/devices/approve", &device_pages.decide);
    @import("admin/branches.zig").register(router);
    register_settings_pages(router);
    @import("admin/plugins.zig").register(router);
    @import("admin/connect.zig").register(router);
    @import("admin/ledger.zig").register(router);
    @import("admin/frame.zig").register(router);
    app_scope.register(router);
    router.get("/admin/settings/:handle", &@import("admin/content/form.zig").settings_page);
    router.get("/admin/structure", &structure_pages.show);
    register_schemas(router);
    router.get("/admin/structure/taxonomies/:handle/terms", &term_pages.list);
    router.get("/admin/terms/new", &term_pages.new_page);
    router.get("/admin/terms/new/editor", &term_pages.new_editor);
    router.post("/admin/terms/create", &term_pages.create);
    router.post("/admin/terms/cells", &term_pages.cells);
    router.post("/admin/terms/markers", &term_pages.markers);
    router.get("/admin/terms/:id", &term_pages.edit);
    router.get("/admin/terms/:id/editor", &term_pages.editor_fragment);
    router.post("/admin/terms/:id/save", &term_pages.save);
    router.post("/admin/terms/:id/action", &term_pages.action);
    router.get("/admin/avatar/:hash", &avatar_pages.show);
    register_media(router);
    router.get("/admin/content", &content_pages.list);
    router.get("/admin/content/new", &content_pages.new_page);
    router.get("/admin/content/new/editor", &content_pages.new_editor);
    router.get("/admin/content/pick", &content_pages.pick);
    router.post("/admin/content/create", &content_pages.create);
    router.post("/admin/content/cells", &content_pages.cells);
    router.post("/admin/content/markers", &content_pages.markers);
    router.get("/admin/content/:id", &content_pages.edit);
    router.get("/admin/content/:id/editor", &content_pages.editor_fragment);
    router.post("/admin/content/:id/save", &content_pages.save);
    router.post("/admin/content/:id/action", &content_pages.action);
    router.post("/admin/app", &app_scope.choose);
    register_views(router);

    std.debug.assert(router.routes_len == before + routes_count);
}

/// The content list's saved views and the defaults a type's list opens with.
fn register_views(router: *http.Router) void {
    std.debug.assert(router.routes_len > 0);

    const before = router.routes_len;

    router.post("/admin/views/create", &content_pages.view_pages.create);
    router.post("/admin/views/:id/save", &content_pages.view_pages.save);
    router.post("/admin/views/:id/rename", &content_pages.view_pages.rename);
    router.post("/admin/views/:id/delete", &content_pages.view_pages.delete);
    router.post("/admin/default-views/save", &content_pages.view_pages.save_default);
    router.post("/admin/default-views/reset", &content_pages.view_pages.reset_default);

    std.debug.assert(router.routes_len == before + 6);
}

/// The media library's pages, and a record's page drawn from its edit copy.
fn register_media(router: *http.Router) void {
    std.debug.assert(router.routes_len > 0);

    const before = router.routes_len;

    router.get("/admin/media", &media_pages.library);
    router.get("/admin/media/:id", &media_pages.file.show);
    router.post("/admin/media/:id", &media_pages.file.save);
    router.post("/admin/media/:id/delete", &media_pages.file.remove);
    router.post("/admin/media/:id/destroy", &media_pages.file.destroy);
    preview_pages.register(router);

    std.debug.assert(router.routes_len == before + 5 + preview_pages.routes_count);
}

/// The admin's own address, which leads on to Content; Build, and its agents step for a tool
/// that opens the agent's terminal itself.
fn register_build(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - 3);

    const before = router.routes_len;
    const build = @import("admin/build.zig");

    router.get("/admin", &auth_pages.home);
    router.get("/admin/build", &build.page);
    router.get("/admin/agents", &build.agents_step);

    std.debug.assert(router.routes_len == before + 3);
}

/// The pages that register themselves: the settings ones before `/admin/settings/:handle`.
fn register_settings_pages(router: *http.Router) void {
    std.debug.assert(router.routes_len > 0);

    @import("admin/merge.zig").register(router);
    @import("admin/background_work.zig").register(router);
    design_pages.register(router);
    security_pages.register(router);
    secret_pages.register(router);
    encryption_key_page.register(router);
    security_vaults_page.register(router);
    provider_pages.register(router);
    user_type_pages.register(router);
    live_pages.register(router);
    removal_pages.register(router);
    trash_pages.register(router);
    media_type_pages.register(router);
    approval_pages.register(router);
    @import("admin/view_as.zig").register(router);
    @import("admin/queue.zig").register(router);
    health_pages.register(router);
    rail_pages.register(router);
    @import("admin/updates.zig").register(router);
    @import("admin/onboarding.zig").register(router);
}

fn register_schemas(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len);
    register_definition(router, "/admin/types", types_pages);
    router.post("/admin/types/:handle/taxonomies", &types_pages.taxonomies);
    register_definition(router, taxonomy_pages.back, taxonomy_pages.Pages);
    register_definition(router, "/admin/structure/settings", @import("admin/setting_types.zig"));
    register_definition(router, "/admin/components", @import("admin/components.zig"));
    router.get("/admin/custom-fields", &@import("admin/custom_fields.zig").list);
    router.get("/admin/custom-fields/new", &@import("admin/custom_fields.zig").new_page);
    router.post("/admin/custom-fields/create", &@import("admin/custom_fields.zig").create);
    router.post("/admin/custom-fields/:handle/delete", &@import("admin/custom_fields.zig").delete);
    router.post("/admin/custom-fields/:handle/update", &@import("admin/field_group.zig").save);
    register_fields(router, "/admin/custom-fields");
}

fn register_definition(router: *http.Router, comptime base: []const u8, comptime Pages: type) void {
    std.debug.assert(base.len > 0);
    router.get(base, &Pages.list);
    router.get(base ++ "/new", &Pages.new_page);
    router.post(base ++ "/create", &Pages.create);
    router.get(base ++ "/:handle/settings", &Pages.settings_page);
    router.post(base ++ "/:handle/update", &Pages.update);
    router.post(base ++ "/:handle/delete", &Pages.delete);
    register_fields(router, base);
}

fn register_fields(router: *http.Router, comptime base: []const u8) void {
    std.debug.assert(base.len > 0);
    const show = if (comptime std.mem.eql(u8, base, "/admin/custom-fields"))
        &@import("admin/field_group.zig").show
    else
        &field_pages.show;
    router.get(base ++ "/:handle", show);
    router.get(base ++ "/:handle/fields/new", &field_pages.new_field);
    router.post(base ++ "/:handle/fields/create", &field_pages.writes.create);
    router.get(base ++ "/:handle/fields/:name", &field_pages.edit);
    router.post(base ++ "/:handle/fields/:name/update", &field_pages.writes.update);
    router.post(base ++ "/:handle/fields/:name/delete", &field_pages.writes.delete);
    router.post(base ++ "/:handle/fields/:name/move", &field_pages.writes.move);
}

fn register_assets(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len - 5);
    assets.register(router);
    router.get("/admin/messages/*", &@import("admin/language.zig").messages);
    router.post("/admin/language", &@import("admin/language.zig").choose);
    router.get("/admin/welcome", &@import("admin/welcome.zig").page);
    router.post("/admin/welcome", &@import("admin/welcome.zig").save);
}

const editor_module = @import("admin/editor.zig");
const zone_module = @import("../lib/zone.zig");

/// One admin request: who is calling, where the answer goes, and a context to dispatch
/// operations with.
pub const Session = struct {
    request: *Request,
    response: *Response,
    arena: std.mem.Allocator,
    project: *Project,
    identity: identity_module.Identity,
    ctx: sdk.Ctx,
    csrf: [auth.csrf.token_len]u8 = undefined,
    /// The language the admin speaks to the person (`language.zig`).
    language: language_module.Language = .{},
    /// Whom an administrator views the admin as (`view_as.zig`), as they chose it on opening:
    /// a role's or a person's name; empty when they are themselves.
    viewing_as: []const u8 = "",
    /// Whose page this is: the plugin a plugin's page belongs to, whose declared words
    /// (`declared`) it shows first; empty for the core's pages.
    domain: []const u8 = "",
    /// The site's time zone: every time the admin shows or takes is on its clock.
    zone: editor_module.SiteZone = editor_module.utc_zone,

    /// The admin's session for the request; null, having answered 503, when who it is could
    /// not be read.
    pub fn open(request: *Request, response: *Response, ctx: *Context) Error!?Session {
        std.debug.assert(ctx.user_data != null);

        const project = Project.of(ctx);
        const identity = try identity_module.identify_or_answer(
            request,
            response,
            ctx.arena,
            project,
        ) orelse return null;
        var session: Session = .{
            .request = request,
            .response = response,
            .arena = ctx.arena,
            .project = project,
            .identity = identity,
            .ctx = identity_module.request_context(project, request, ctx.arena, identity.caller),
        };

        _ = identity.csrf_token(project, &session.csrf);

        // Narrowed to an app, the admin reaches what the app reaches: the types living in
        // it or shared with it, of the project's own and of its plugins.
        switch (app_scope.of(&session)) {
            .app => |app| {
                session.ctx.app_plugins = app.spec.plugins;
                session.ctx.app_reach = app.spec.name;
            },
            .all => {},
        }

        // Viewed as a role or a person: their roles and reads, nothing written.
        @import("admin/view_as.zig").apply(&session);

        std.debug.assert(session.ctx.now_ms > 0);

        const now_ms = session.ctx.now_ms;

        identity_module.repair_hint(project, request, response, ctx.arena, &identity, now_ms);
        session.language = language_module.of(&session);
        session.ctx.language = .{
            .locale = session.language.locale,
            .translator = session.language.translator,
            .catalogue = session.language.script,
        };
        session.zone = editor_module.zone_in(&session.ctx, ctx.arena) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            // The site's clock could not be read: no page shows or takes a time on a wrong one.
            try response.set_body(
                .service_unavailable,
                "text/plain; charset=utf-8",
                "The site's settings could not be read right now. Try again in a moment.",
            );

            return null;
        };

        return session;
    }

    /// A stored moment (UTC) as the site's clock reads it, for showing; zero and below
    /// (never happened) are kept as they are.
    pub fn local_ms(session: *const Session, utc_ms: i64) i64 {
        std.debug.assert(session.zone.rule.len > 0);

        if (utc_ms <= 0) {
            return utc_ms;
        }

        const local = utc_ms + zone_module.offset_ms(session.zone.rule, utc_ms);

        std.debug.assert(local > utc_ms - std.time.ms_per_day);

        return @max(local, 0);
    }

    pub const TranslatedOptions = struct {
        /// What fills the message's `{name}` placeholders.
        values: []const Placeholder = &.{},
    };

    /// `Publr.t` for text the adapters write: the message in the person's language.
    pub fn translated(
        session: *const Session,
        id: []const u8,
        options: TranslatedOptions,
    ) Error![]const u8 {
        return language_module.text(session, "", "", id, options.values);
    }

    /// A declared label (a status, a page in the sidebar, a field kind) in the person's
    /// language: words written in a declaration, collected for translators from there
    /// (`scripts/i18n.zig --declared`), looked up as they stand in the words of whose page
    /// this is (`domain`), else the core's.
    pub fn declared(session: *const Session, label: []const u8) Error![]const u8 {
        return session.declared_by(session.domain, label);
    }

    /// A label of what is named under its plugin (`guestbook.in_review`), in that plugin's
    /// words; a name with no plugin's part is the core's.
    pub fn declared_named(
        session: *const Session,
        name: []const u8,
        label: []const u8,
    ) Error![]const u8 {
        std.debug.assert(name.len > 0);

        const dot = std.mem.indexOfScalar(u8, name, '.') orelse {
            return session.declared_by("", label);
        };

        return session.declared_by(name[0..dot], label);
    }

    /// A label `owner` declares (a plugin's name; empty: the core), in its words: its
    /// translation plugin's, else the core's, never another plugin's.
    pub fn declared_by(
        session: *const Session,
        owner: []const u8,
        label: []const u8,
    ) Error![]const u8 {
        if (label.len == 0) {
            return label;
        }

        return language_module.text(session, owner, "", label, &.{});
    }

    /// A declared message meant in `context` (a type's forms), in `owner`'s words.
    pub fn declared_in(
        session: *const Session,
        owner: []const u8,
        context: []const u8,
        id: []const u8,
    ) Error![]const u8 {
        return language_module.text(session, owner, context, id, &.{});
    }

    /// The message meant in `context` (`verb`).
    pub fn translated_in(
        session: *const Session,
        context: []const u8,
        id: []const u8,
    ) Error![]const u8 {
        return language_module.text(session, "", context, id, &.{});
    }

    /// The message for `count` of something: `("{count} record", "{count} records", n)`.
    pub fn translated_count(
        session: *const Session,
        one: []const u8,
        other: []const u8,
        count: u64,
    ) Error![]const u8 {
        return language_module.counted(session, one, other, count, &.{});
    }

    /// `translated_count` with more placeholders than `{count}`.
    pub fn translated_counted(
        session: *const Session,
        one: []const u8,
        other: []const u8,
        count: u64,
        options: TranslatedOptions,
    ) Error![]const u8 {
        return language_module.counted(session, one, other, count, options.values);
    }

    pub fn signed_in(session: *const Session) bool {
        std.debug.assert(session.ctx.now_ms > 0);
        std.debug.assert(session.project.connection.transaction_depth == 0);

        return session.identity.session != null;
    }

    pub fn csrf_token(session: *const Session) []const u8 {
        std.debug.assert(session.signed_in());
        std.debug.assert(session.csrf.len == auth.csrf.token_len);

        return &session.csrf;
    }

    /// Same-origin and, when signed in, a valid `csrf` form field.
    pub fn guard(session: *const Session, form: *const Form) bool {
        return session.refusal(form) == null;
    }

    /// Why a post is refused, or null when it is our own page's: `RefusedCrossSite` from
    /// another site, `StalePage` from our own page whose token no longer matches (drawn
    /// before a sign-in or a restart).
    pub fn refusal(session: *const Session, form: *const Form) ?anyerror {
        std.debug.assert(session.request.method() == .post);
        std.debug.assert(form.len <= form_pairs_max);

        const origin = identity_module.origin_of(session.request);
        const identity_session = session.identity.session orelse {
            return if (origin == .foreign) error.RefusedCrossSite else null;
        };

        if (origin != .same) {
            return error.RefusedCrossSite;
        }

        const provided = form.get("csrf") orelse "";
        const secret = session.project.auth.secret;

        if (auth.csrf.verify(secret, identity_session.id, provided)) {
            return null;
        }

        return error.StalePage;
    }
};

/// What every page reads as `Publr.request`, and how a page stands in its sidebar.
pub const chrome = @import("admin/chrome.zig");

/// A signed-in page: the view with its own data, and the request its layout reads the
/// chrome from (who is signed in, the area of the address, its sidebar, the top bar).
/// `options` place a page whose sidebar entry the address alone does not say.
pub fn screen(
    session: *const Session,
    status: Status,
    comptime View: type,
    props: View.Props,
    options: chrome.Options,
) Error!void {
    std.debug.assert(session.response.body.len == 0);
    std.debug.assert(@hasDecl(View, "render"));

    // Plugins just enabled ask their onboarding steps first, on the admin's main pages.
    if (status == .ok and try @import("admin/onboarding.zig").opened(session)) {
        return;
    }

    const request = try chrome.request_of(session, options);

    try render.page(session.response, session.arena, request, status, View, props);
}

/// One row action, resolved for a row: what the menu item says and where it goes.
pub const RowLink = struct {
    label: []const u8,
    href: []const u8,
};

/// The actions plugins put on the rows of `slot`, for a row named `name` of `kind`, as the
/// person `ctx` is: those whose operation they may call, `{name}` in their paths filled in.
pub fn row_actions(
    ctx: *const sdk.Ctx,
    comptime slot: []const u8,
    kind: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const RowLink {
    std.debug.assert(ctx.caller != .anonymous);
    std.debug.assert(name.len > 0);

    var links: std.ArrayList(RowLink) = .empty;

    inline for (registry.row_actions) |action| {
        const here = comptime std.mem.eql(u8, action.slot, slot);
        const fits = action.kind.len == 0 or std.mem.eql(u8, action.kind, kind);

        if (here and fits and registry.SDK.may(ctx, action.operation)) {
            const href = try std.mem.replaceOwned(u8, ctx.arena, action.path, "{name}", name);

            try links.append(ctx.arena, .{
                .label = action.label,
                .href = href,
            });
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return links.items;

    // An installed plugin's actions lead only into the admin, through its own operations.
    for (sandboxed.manifests()) |manifest| {
        for (manifest.row_actions) |action| {
            const fits = action.kind.len == 0 or std.mem.eql(u8, action.kind, kind);
            const into_admin = std.mem.startsWith(u8, action.path, "/admin/") and
                std.mem.indexOf(u8, action.path, "//") == null;
            const own = std.mem.startsWith(u8, action.operation, manifest.name) and
                sandboxed.find(action.operation) != null;

            if (!std.mem.eql(u8, action.slot, slot) or !fits or !into_admin or !own) {
                continue;
            }

            if (registry.SDK.may_named(ctx, action.operation)) {
                const path = action.path;
                const href = try std.mem.replaceOwned(u8, ctx.arena, path, "{name}", name);

                try links.append(ctx.arena, .{
                    .label = action.label,
                    .href = href,
                });
            }
        }
    }

    return links.items;
}

pub const nav = @import("admin/nav.zig");
/// The Settings sidebar, for a plugin's settings page to show like the core's.
pub const settings_nav = @import("admin/settings_nav.zig");
pub const nav_content = nav.nav_content;

/// The field kinds the session's project knows: the build's, then its installed plugins'.
pub fn kinds_of(session: *const Session) []const compare.Kind {
    std.debug.assert(session.signed_in());

    return registry.kinds(&session.ctx);
}

/// Sign-in required, by an account that may use the admin: answers null after
/// redirecting to the login page otherwise.
pub fn require(request: *Request, response: *Response, ctx: *Context) Error!?Session {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(response.headers_len == 0);

    const session = (try Session.open(request, response, ctx)) orelse return null;

    if (!session.signed_in()) {
        try response.redirect(.see_other, try login_for(&session));

        return null;
    }

    // An account whose roles reach none of the admin's operations (an app's member) is
    // turned back at every admin URL, to the login page that says so.
    if (!registry.SDK.reaches_admin(&session.ctx)) {
        try response.redirect(.see_other, "/admin/login");

        return null;
    }

    return session;
}

/// A switch to a copy whose server is still starting (`BeingMade`): the request is routed
/// again in a moment, never holding the server, and the page opens by itself once the copy
/// answers; true when it waits, the handler then returning at once.
pub fn waits_for_copy(session: *const Session, ctx: *Context, err: anyerror) Error!bool {
    std.debug.assert(@errorName(err).len > 0);

    const failure = session.ctx.failure orelse return false;

    if (err != error.Failed or !std.mem.eql(u8, failure.name, "BeingMade")) {
        return false;
    }

    return asked_again.again(ctx);
}

/// A one-line failure page with a way back.
pub fn fail(session: *const Session, err: anyerror, back: []const u8) Error!void {
    std.debug.assert(back.len > 0);
    std.debug.assert(@errorName(err).len > 0);

    // A plugin's own failure says what went wrong in its own words.
    const failure = if (err == error.Failed) session.ctx.failure else null;
    const text = if (failure) |declared| declared.message else @errorName(err);

    if (err == error.NotFound) {
        const heading = try session.translated("There is no such page", .{});
        const said = try session.translated(
            "What this address points to does not exist: it was removed, or never made.",
            .{},
        );

        return message(session, heading, said, &.{}, back, .{
            .status = .not_found,
        });
    }

    if (err == error.StalePage) {
        const heading = try session.translated("This page is out of date", .{});
        const said = try session.translated(
            "It was opened before you signed in again or the site restarted, so nothing was " ++
                "changed. Reload it and try again.",
            .{},
        );

        return message(session, heading, said, &.{}, back, .{
            .status = .forbidden,
        });
    }

    if (err == error.Denied) {
        const heading = try session.translated("This is not yours to open", .{});
        const said = try session.translated(
            "Your account may not see or change what this page is for.",
            .{},
        );

        return message(session, heading, said, &.{}, back, .{
            .status = .forbidden,
        });
    }

    // Refused input says why in its problems, each named by where it was.
    if (err == error.Invalid and session.ctx.problems.len > 0) {
        const Said = struct {
            path: []const u8,
            message: []const u8,
        };
        const said = try session.arena.alloc(Said, session.ctx.problems.len);

        for (session.ctx.problems, said) |problem, *one| {
            one.* = .{
                .path = problem.field,
                .message = problem.message,
            };
        }

        return message(session, try session.translated(
            "Something went wrong",
            .{},
        ), try session.translated("It could not be done as asked:", .{}), said, back, .{});
    }

    // Out of memory is the server's failure, never a page that answered: said with a 500.
    const status: Status = if (err == error.OutOfMemory) .internal_server_error else .ok;

    try message(session, try session.translated(
        "Something went wrong",
        .{},
    ), text, &.{}, back, .{
        .status = status,
    });
}

pub const MessageOptions = struct {
    /// A page that is not there says so to the browser and to whatever asks before showing
    /// it (the AI workspace's preview).
    status: Status = .ok,
};

/// The problems page: what was refused and why, with a way back.
pub fn message(
    session: *const Session,
    heading: []const u8,
    text: []const u8,
    problems: anytype,
    back: []const u8,
    options: MessageOptions,
) Error!void {
    std.debug.assert(heading.len > 0);
    std.debug.assert(back.len > 0);

    var items: std.ArrayList(views.Message.ProblemsItem) = .empty;

    for (problems) |problem| {
        items.append(session.arena, .{
            .code = problem.path,
            .text = problem.message,
        }) catch {
            return error.OutOfMemory;
        };
    }

    // The chrome stays in the area of the address that failed: a refused plugin action
    // stays under Settings. Before sign-in there is none.
    const request = try chrome.request_of(session, .{});

    try render.page(session.response, session.arena, request, options.status, views.Message, .{
        .heading = heading,
        .text = text,
        .problems = items.items,
        .link_href = back,
        .link_label = try session.translated("Back", .{}),
    });
}

/// Unix milliseconds as `YYYY-MM-DD HH:MM`, UTC.
pub fn time_text(arena: std.mem.Allocator, ms: i64) []const u8 {
    std.debug.assert(ms >= 0);
    std.debug.assert(ms < 1 << 50);

    const epoch: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@divFloor(ms, 1000)),
    };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();

    return std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    }) catch "";
}

const routes = @import("../server/routes.zig");

pub const Flow = struct {
    inner: routes.testing.Flow,
    cookie: []const u8 = "",

    pub fn call(
        flow: *Flow,
        method: []const u8,
        path: []const u8,
        body: []const u8,
    ) !http.Response {
        std.debug.assert(method.len > 0);
        std.debug.assert(path.len > 0);

        const head_text = try std.fmt.allocPrint(
            flow.inner.arena,
            "{s} {s} HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\nCookie: {s}\r\n" ++
                "Content-Length: 0\r\n\r\n",
            .{ method, path, flow.cookie },
        );
        const response = try flow.inner.call(head_text, body);

        // The session, as a browser keeps it: the signed-in hint beside it is not it.
        if (response.header("Set-Cookie")) |cookie| {
            if (std.mem.startsWith(u8, cookie, identity_module.cookie_name ++ "=")) {
                flow.cookie = cookie[0..std.mem.indexOfScalar(u8, cookie, ';').?];
            }
        }

        return response;
    }

    fn get_data(flow: *Flow, path: []const u8) !http.Response {
        std.debug.assert(path.len > 0);
        std.debug.assert(flow.cookie.len > 0);

        const head = try std.fmt.allocPrint(
            flow.inner.arena,
            "GET {s} HTTP/1.1\r\nHost: h\r\nCookie: {s}\r\n" ++
                "Accept: application/json\r\nContent-Length: 0\r\n\r\n",
            .{ path, flow.cookie },
        );

        return flow.inner.call(head, "");
    }

    /// A fetch from a page's script: `Publr-Fragment` names the fragment wanted.
    fn get_fragment(
        flow: *Flow,
        path: []const u8,
        fragment: []const u8,
        below: []const u8,
    ) !http.Response {
        std.debug.assert(path.len > 0);
        std.debug.assert(fragment.len > 0);

        const head_text = try std.fmt.allocPrint(
            flow.inner.arena,
            "GET {s} HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\nCookie: {s}\r\n" ++
                "Publr-Fragment: {s}\r\nPublr-Below: {s}\r\nContent-Length: 0\r\n\r\n",
            .{ path, flow.cookie, fragment, below },
        );

        return flow.inner.call(head_text, "");
    }

    /// A post from a page's script: the same form, with `Publr-Fragment` naming the answer.
    pub fn post_fragment(
        flow: *Flow,
        path: []const u8,
        body: []const u8,
        fragment: []const u8,
    ) !http.Response {
        std.debug.assert(path.len > 0);
        std.debug.assert(fragment.len > 0);

        const head_text = try std.fmt.allocPrint(
            flow.inner.arena,
            "POST {s} HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\nCookie: {s}\r\n" ++
                "Publr-Fragment: {s}\r\nContent-Length: 0\r\n\r\n",
            .{ path, flow.cookie, fragment },
        );

        return flow.inner.call(head_text, body);
    }

    pub fn csrf_of(flow: *Flow, html: []const u8) []const u8 {
        std.debug.assert(html.len > 0);
        std.debug.assert(flow.cookie.len > 0);

        const marker = "name=\"csrf\" value=\"";
        const at = std.mem.indexOf(u8, html, marker).? + marker.len;

        return html[at .. at + auth.csrf.token_len];
    }
};

test "admin over http: setup, login, types and content through plain forms" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var flow: Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena_state.allocator());

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    const fresh = try flow.call("GET", "/admin", "");
    try std.testing.expectEqualStrings("/admin/setup", fresh.header("Location").?);

    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    const created = try flow.call("POST", "/admin/setup", setup_body);
    try std.testing.expectEqualStrings("/admin/content", created.header("Location").?);
    try std.testing.expect(std.mem.startsWith(u8, flow.cookie, "publr_session="));

    const home = try flow.call("GET", "/admin", "");
    try std.testing.expectEqualStrings("/admin/content", home.header("Location").?);

    const here = try flow.call("GET", "/admin/build", "");
    try std.testing.expect(std.mem.indexOf(u8, here.body, "What do you want to build?") != null);
    try std.testing.expect(std.mem.indexOf(u8, here.body, "Move my site") != null);
    try std.testing.expect(std.mem.indexOf(u8, here.body, "<textarea") != null);
    try std.testing.expect(std.mem.indexOf(u8, here.body, "href=\"/admin/build\"") != null);

    const old_link = try flow.call("GET", "/admin?tool=cursor", "");
    try std.testing.expectEqualStrings(
        "/admin/settings/devices?tool=cursor",
        old_link.header("Location").?,
    );

    const kind_link = try flow.call("GET", "/admin?kind=website", "");
    try std.testing.expectEqualStrings(
        "/admin/build?kind=website",
        kind_link.header("Location").?,
    );

    const moving = try flow.call("GET", "/admin/build?kind=move", "");
    try std.testing.expect(std.mem.indexOf(u8, moving.body, "Its address") != null);

    const handed_on = try flow.call("GET", "/admin?ask=Add+a+page&page=%2Fabout", "");
    try std.testing.expectEqualStrings(
        "/admin/build?ask=Add+a+page&page=%2Fabout",
        handed_on.header("Location").?,
    );

    const handed = try flow.call("GET", "/admin/build?ask=Add+a+page", "");
    try std.testing.expect(std.mem.indexOf(u8, handed.body, "Add a page") != null);

    const owner = (try store.users.find_by_email(
        &harness.fixture.connection,
        arena_state.allocator(),
        "ada@example.com",
    )).?.user.id;

    _ = try store.devices.create(
        &harness.fixture.connection,
        std.testing.io,
        arena_state.allocator(),
        .{
            .user_id = owner,
            .name = ai_model.device_name,
            .scope = "production",
        },
        1,
    );

    const lending = try flow.call("GET", "/admin/build", "");
    try std.testing.expect(std.mem.indexOf(u8, lending.body, "build-with-") == null);

    _ = try store.devices.create(
        &harness.fixture.connection,
        std.testing.io,
        arena_state.allocator(),
        .{
            .user_id = owner,
            .name = "Cursor on studio",
            .scope = "production",
        },
        2,
    );

    const connected = try flow.call("GET", "/admin/build", "");
    try std.testing.expect(std.mem.indexOf(u8, connected.body, "Cursor · studio") != null);
    try std.testing.expect(std.mem.indexOf(u8, connected.body, "Opens in Cursor") != null);

    // Connect a tool gives one prompt that sets any agent up and signs it in at this site;
    // apps set up in their own settings keep their steps: Cursor's link, the chat apps' own.
    const devices_page = try flow.call("GET", "/admin/settings/devices", "");
    try std.testing.expect(std.mem.indexOf(u8, devices_page.body, "Connect a tool") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, devices_page.body, "Run publr login http://h.") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, devices_page.body, "Copy prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, devices_page.body, "http://h/mcp") != null);
    const add_link = "cursor://anysphere.cursor-deeplink/mcp/install?name=publr-h&amp;config=";
    try std.testing.expect(std.mem.indexOf(u8, devices_page.body, add_link) != null);
    const connector = "choose Add custom connector";
    try std.testing.expect(std.mem.indexOf(u8, devices_page.body, connector) != null);

    const structure = try flow.call("GET", "/admin/structure", "");
    try std.testing.expectEqual(.ok, structure.status);

    const destinations = [_][]const u8{
        "/admin/types",      "/admin/structure/taxonomies", "/admin/structure/settings",
        "/admin/components", "/admin/custom-fields",
    };

    for (destinations) |destination| {
        try std.testing.expect(std.mem.indexOf(u8, structure.body, destination) != null);
        const page = try flow.call("GET", destination, "");
        try std.testing.expectEqual(.ok, page.status);
    }

    const types_page = try flow.call("GET", "/admin/types", "");
    const types_title = "<title>Content types · Publr</title>";
    try std.testing.expect(std.mem.indexOf(u8, types_page.body, types_title) != null);
    const csrf_token = flow.csrf_of(types_page.body);
    const arena = flow.inner.arena;

    const type_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=record&name=Post&handle=post",
        .{csrf_token},
    );
    const type_created = try flow.call("POST", "/admin/types/create", type_body);
    try std.testing.expectEqualStrings("/admin/types/post", type_created.header("Location").?);
    const slug_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=slug&parent=&name=slug&label=Slug&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", slug_body);
    const fields_page = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, fields_page.body, ">Slug</a>") != null);
    const split_button = "data-part=\"split-button\"";
    const form_preview = "data-part=\"form-preview\"";
    const editor_part = "data-part=\"record-editor\"";
    try std.testing.expect(std.mem.indexOf(u8, fields_page.body, split_button) != null);
    try std.testing.expect(std.mem.indexOf(u8, fields_page.body, form_preview) != null);
    try std.testing.expect(std.mem.indexOf(u8, fields_page.body, editor_part) != null);
    const title_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=string&parent=&name=title&label=Title&required=1&title=1&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", title_body);
    const bad_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=string&parent=&name=Bad+Name&label=Bad&next=finish",
        .{csrf_token},
    );
    const refused = try flow.call("POST", "/admin/types/post/fields/create", bad_body);
    try std.testing.expect(refused.header("Location") == null);
    try std.testing.expect(std.mem.indexOf(u8, refused.body, "field name must be") != null);
    try std.testing.expect(std.mem.indexOf(u8, refused.body, "value=\"Bad Name\"") != null);
    const group_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=repeater&parent=&name=gallery&label=Gallery&next=finish",
        .{csrf_token},
    );
    const group_created = try flow.call("POST", "/admin/types/post/fields/create", group_body);
    const group_page = "/admin/types/post/fields/gallery";
    try std.testing.expectEqualStrings(group_page, group_created.header("Location").?);
    const caption_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=string&parent=gallery&name=caption&label=Caption&next=finish",
        .{csrf_token},
    );
    const caption_created = try flow.call("POST", "/admin/types/post/fields/create", caption_body);
    try std.testing.expectEqualStrings(group_page, caption_created.header("Location").?);
    const gallery = try flow.call("GET", group_page, "");
    try std.testing.expect(std.mem.indexOf(u8, gallery.body, ">Caption</a>") != null);
    const gallery_level = "data-url=\"/admin/types/post/fields/gallery\"";
    const caption_level = "data-url=\"/admin/types/post/fields/gallery.caption\"";
    try std.testing.expect(std.mem.indexOf(u8, gallery.body, gallery_level) != null);
    try std.testing.expect(std.mem.indexOf(u8, gallery.body, caption_level) == null);
    const caption_path = "/admin/types/post/fields/gallery.caption";
    const caption_page = try flow.call("GET", caption_path, "");
    try std.testing.expect(std.mem.indexOf(u8, caption_page.body, gallery_level) == null);
    try std.testing.expect(std.mem.indexOf(u8, caption_page.body, caption_level) != null);
    try std.testing.expect(std.mem.indexOf(u8, caption_page.body, "id=\"field-2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, caption_page.body, ">Fields</a>") != null);
    const caption_panel = try flow.get_fragment(caption_path, "panel", "Gallery");
    try std.testing.expect(std.mem.indexOf(u8, caption_panel.body, "<title>") == null);
    try std.testing.expect(std.mem.indexOf(u8, caption_panel.body, gallery_level) == null);
    try std.testing.expect(std.mem.indexOf(u8, caption_panel.body, ">Gallery</a>") != null);
    const panel_content = "data-part=\"type-panel-content\"";
    try std.testing.expect(std.mem.indexOf(u8, caption_panel.body, panel_content) != null);
    const picker = try flow.call("GET", "/admin/types/post/fields/new", "");
    const text_card = "/admin/types/post/fields/new?kind=text&amp;parent=\"";
    try std.testing.expect(std.mem.indexOf(u8, picker.body, text_card) != null);
    try std.testing.expect(std.mem.indexOf(u8, picker.body, "data-part=\"type-level\"") != null);
    const field_form = try flow.call("GET", "/admin/types/post/fields/new?kind=text", "");
    try std.testing.expect(std.mem.indexOf(u8, field_form.body, "name=\"max_len\"") != null);
    const field_form_part = "data-part=\"field-form\"";
    try std.testing.expect(std.mem.indexOf(u8, field_form.body, field_form_part) != null);
    const preview_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=text&parent=&name=&label=&help=Seen+in+the+preview&next=finish",
        .{csrf_token},
    );
    const create_path = "/admin/types/post/fields/create";
    const previewed = try flow.post_fragment(create_path, preview_body, "preview");
    try std.testing.expect(std.mem.indexOf(u8, previewed.body, "<title>") == null);
    try std.testing.expect(std.mem.indexOf(u8, previewed.body, editor_part) != null);
    try std.testing.expect(std.mem.indexOf(u8, previewed.body, "Untitled field") != null);
    try std.testing.expect(std.mem.indexOf(u8, previewed.body, "Seen in the preview") != null);
    const not_saved = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, not_saved.body, "Untitled field") == null);
    const field_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=text&parent=&name=body&label=Body&searchable=1&rows=8&many=1&next=another",
        .{csrf_token},
    );
    const field_created = try flow.call("POST", "/admin/types/post/fields/create", field_body);
    const picker_again = "/admin/types/post/fields/new?parent=";
    try std.testing.expectEqualStrings(picker_again, field_created.header("Location").?);
    const with_body = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, with_body.body, ">Body</a>") != null);
    const body_page = try flow.call("GET", "/admin/types/post/fields/body", "");
    try std.testing.expect(std.mem.indexOf(u8, body_page.body, "value=\"8\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_page.body, "value=\"1\" checked") != null);
    const move_body = try std.fmt.allocPrint(arena, "csrf={s}&direction=up", .{csrf_token});
    _ = try flow.call("POST", "/admin/types/post/fields/body/move", move_body);
    const reordered = try flow.call("GET", "/admin/types/post", "");
    const body_at = std.mem.indexOf(u8, reordered.body, ">Body</a>").?;
    const gallery_at = std.mem.indexOf(u8, reordered.body, ">Gallery</a>").?;
    try std.testing.expect(body_at < gallery_at);
    const titled = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, titled.body, "Text, the title") != null);
    const panel_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=boolean&parent=&name=flag&label=Flag&next=finish",
        .{csrf_token},
    );
    const panel_saved = try flow.post_fragment(create_path, panel_body, "panel");
    try std.testing.expectEqualStrings("/admin/types/post", panel_saved.header("Publr-Location").?);
    try std.testing.expectEqual(@as(usize, 0), panel_saved.body.len);
    const with_flag = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, with_flag.body, ">Flag</a>") != null);
    const nameless = try std.fmt.allocPrint(arena, "csrf={s}&kind=record&name=&handle=", .{
        csrf_token,
    });
    const head_refused = try flow.call("POST", "/admin/types/create", nameless);
    try std.testing.expect(head_refused.header("Location") == null);
    const inline_error = "data-part=\"field-error\"";
    try std.testing.expect(std.mem.indexOf(u8, head_refused.body, inline_error) != null);
    const described = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=component&name=Seo&handle=seo&description=Meta+tags+of+a+page",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/components/create", described);
    const seo_settings = try flow.call("GET", "/admin/components/seo/settings", "");
    try std.testing.expect(std.mem.indexOf(u8, seo_settings.body, "Meta tags of a page") != null);
    const sku_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=string&parent=&name=sku&label=SKU&unique=1&limit_length=1&min_len=2" ++
            "&max_len=12&length_message=Two+to+twelve&help=As+printed&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", sku_body);
    const sku_page = try flow.call("GET", "/admin/types/post/fields/sku", "");
    try std.testing.expect(std.mem.indexOf(u8, sku_page.body, "value=\"Two to twelve\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sku_page.body, "id=\"unique\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sku_page.body, "value=\"As printed\"") != null);
    const no_default = "You cannot set a default value for unique fields.";
    try std.testing.expect(std.mem.indexOf(u8, sku_page.body, no_default) != null);
    const subtitle_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=string&parent=&name=subtitle&label=Subtitle&default=Untitled&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", subtitle_body);
    const when_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=datetime&parent=&name=when&label=When&limit_range=1&min=2026-01-01" ++
            "&date_format=date&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", when_body);
    const when_page = try flow.call("GET", "/admin/types/post/fields/when", "");
    try std.testing.expect(std.mem.indexOf(u8, when_page.body, "value=\"2026-01-01\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, when_page.body, "value=\"date\" selected") != null);
    const cover_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=media&parent=&name=cover&label=Cover&limit_size=1&size_max=2" ++
            "&size_max_unit=mb&limit_types=1&media_types=image&media_create=1&media_link=1" ++
            "&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", cover_body);
    const cover_page = try flow.call("GET", "/admin/types/post/fields/cover", "");
    try std.testing.expect(std.mem.indexOf(u8, cover_page.body, "value=\"mb\" selected") != null);
    const image_ticked = "name=\"media_types\" value=\"image\" checked";
    try std.testing.expect(std.mem.indexOf(u8, cover_page.body, image_ticked) != null);
    const no_media_default = "Not available for this field type";
    try std.testing.expect(std.mem.indexOf(u8, cover_page.body, no_media_default) != null);
    const flag_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=boolean&parent=&name=featured&label=Featured&true_label=Shown" ++
            "&false_label=Hidden&boolean_control=radio&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", flag_body);
    const flag_page = try flow.call("GET", "/admin/types/post/fields/featured", "");
    try std.testing.expect(std.mem.indexOf(u8, flag_page.body, "id=\"required\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, flag_page.body, "value=\"radio\" selected") != null);
    const tone_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=select&parent=&name=tone&label=Tone&many=1&choices=a+%7C+Alpha%0Ab" ++
            "&select_control=list&limit_items=1&items_max=2&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", tone_body);
    const tone_page = try flow.call("GET", "/admin/types/post/fields/tone", "");
    try std.testing.expect(std.mem.indexOf(u8, tone_page.body, "a | Alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, tone_page.body, "id=\"limit_items\"") != null);
    const site_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=url&parent=&name=site&label=Site&limit_schemes=1&schemes=https" ++
            "&limit_hosts=1&hosts=publr.dev&next=finish",
        .{csrf_token},
    );
    _ = try flow.call("POST", "/admin/types/post/fields/create", site_body);
    const site_page = try flow.call("GET", "/admin/types/post/fields/site", "");
    const https_ticked = "name=\"schemes\" value=\"https\" checked";
    try std.testing.expect(std.mem.indexOf(u8, site_page.body, https_ticked) != null);
    try std.testing.expect(std.mem.indexOf(u8, site_page.body, ">publr.dev</textarea>") != null);
    const seeded_page = try flow.call("GET", "/admin/content/new?type=post", "");
    try std.testing.expect(std.mem.indexOf(u8, seeded_page.body, "value=\"Untitled\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, seeded_page.body, "As printed") != null);
    try std.testing.expect(std.mem.indexOf(u8, seeded_page.body, "type=\"date\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, seeded_page.body, ">Shown</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, seeded_page.body, "name=\"tone[0]\"") != null);
    const new_entry_page = try flow.call("GET", "/admin/content/new?type=post", "");
    try std.testing.expect(std.mem.indexOf(u8, new_entry_page.body, "name=\"title\"") != null);
    const type_link = "href=\"/admin/types/post\"";
    try std.testing.expect(std.mem.indexOf(u8, new_entry_page.body, type_link) != null);

    const settings_body = try std.fmt.allocPrint(
        flow.inner.arena,
        "csrf={s}&kind=settings&name=Homepage&public=1",
        .{csrf_token},
    );
    const settings_created = try flow.call(
        "POST",
        "/admin/structure/settings/create",
        settings_body,
    );
    const settings_page_location = settings_created.header("Location").?;
    try std.testing.expectEqualStrings(
        "/admin/structure/settings/homepage",
        settings_page_location,
    );
    const settings_content = try flow.call("GET", "/admin/content?type=homepage", "");
    const settings_location = settings_content.header("Location").?;
    try std.testing.expectEqualStrings("/admin/settings/homepage", settings_location);
    const settings_again = try flow.call("GET", "/admin/content?type=homepage", "");
    try std.testing.expectEqualStrings(settings_location, settings_again.header("Location").?);

    // What agents asked waits where they work, never in a list of its own: Build has no
    // Approvals or Removals tab.
    const start_page = try flow.call("GET", "/admin/build", "");
    const approvals_tab = "href=\"/admin/approvals\"";
    const removals_tab = "href=\"/admin/removals\"";
    try std.testing.expect(std.mem.indexOf(u8, start_page.body, approvals_tab) == null);
    try std.testing.expect(std.mem.indexOf(u8, start_page.body, removals_tab) == null);

    const no_csrf = try flow.call("POST", "/admin/content/create", "type=post&title=Nope");
    try std.testing.expect(std.mem.indexOf(u8, no_csrf.body, "This page is out of date") != null);

    const entry_body = try std.fmt.allocPrint(arena, "csrf={s}&type=post&title=Hello", .{
        csrf_token,
    });
    const entry_created = try flow.call("POST", "/admin/content/create", entry_body);
    const location = entry_created.header("Location").?;
    try std.testing.expect(std.mem.startsWith(u8, location, "/admin/content/"));

    const build_page = try flow.call("GET", "/admin/build", "");
    try std.testing.expect(std.mem.indexOf(u8, build_page.body, "Recent changes") == null);
    try std.testing.expect(std.mem.indexOf(u8, build_page.body, "Waiting for you") == null);

    const edit_page = try flow.call("GET", location, "");
    try std.testing.expect(std.mem.indexOf(u8, edit_page.body, "value=\"Hello\"") != null);
    // The buttons are drawn by the browser from the editor's transferred state.
    const publish_button = "&quot;label&quot;:&quot;Publish&quot;";
    try std.testing.expect(std.mem.indexOf(u8, edit_page.body, publish_button) != null);

    const publish_path = try std.fmt.allocPrint(arena, "{s}/action", .{location});
    const publish_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&do=publish&expected_version=1",
        .{csrf_token},
    );
    _ = try flow.call("POST", publish_path, publish_body);
    const published = try flow.call("GET", location, "");
    const published_marker = ">Published</";
    try std.testing.expect(std.mem.indexOf(u8, published.body, published_marker) != null);

    const save_path = try std.fmt.allocPrint(arena, "{s}/save", .{location});
    const parked_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&title=Hello+again&expected_version=2",
        .{csrf_token},
    );
    _ = try flow.call("POST", save_path, parked_body);
    const changed = try flow.call("GET", location, "");
    try std.testing.expect(std.mem.indexOf(u8, changed.body, "unpublished changes") != null);
    try std.testing.expect(std.mem.indexOf(u8, changed.body, "value=\"Hello again\"") != null);
    const revisions_path = try std.fmt.allocPrint(arena, "{s}/revisions", .{location});
    const versions = try flow.call("GET", revisions_path, "");
    try std.testing.expect(std.mem.indexOf(u8, versions.body, ">revision</span>") == null);
    _ = try flow.call("GET", location, "");

    const publish_changes = "&quot;label&quot;:&quot;Publish changes&quot;";
    const discard_changes = "&quot;label&quot;:&quot;Discard changes&quot;";
    try std.testing.expect(std.mem.indexOf(u8, changed.body, publish_changes) != null);
    try std.testing.expect(std.mem.indexOf(u8, changed.body, discard_changes) != null);

    // A draft without its required title saves; only publishing asks for it.
    const untitled_body = try std.fmt.allocPrint(arena, "csrf={s}&type=post", .{csrf_token});
    const untitled = try flow.call("POST", "/admin/content/create", untitled_body);
    try std.testing.expect(std.mem.indexOf(u8, untitled.body, ">required</span>") == null);

    const apply_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&do=publish&expected_version=3",
        .{csrf_token},
    );
    _ = try flow.call("POST", publish_path, apply_body);
    const with_versions = try flow.call("GET", revisions_path, "");
    try std.testing.expect(std.mem.indexOf(u8, with_versions.body, ">revision</span>") != null);
    const first_version = try std.fmt.allocPrint(arena, "{s}/revisions/1", .{location});
    const shown = try flow.call("GET", first_version, "");
    try std.testing.expect(std.mem.indexOf(u8, shown.body, "&quot;Hello&quot;") != null);
    const restore_path = try std.fmt.allocPrint(arena, "{s}/restore", .{location});
    const restore_body = try std.fmt.allocPrint(arena, "csrf={s}&seq=1&expected_version=4", .{
        csrf_token,
    });
    const restored = try flow.call("POST", restore_path, restore_body);
    try std.testing.expectEqualStrings(location, restored.header("Location").?);
    const after_restore = try flow.call("GET", location, "");
    try std.testing.expect(std.mem.indexOf(u8, after_restore.body, "value=\"Hello\"") != null);
    const parked_note = "unpublished changes";
    try std.testing.expect(std.mem.indexOf(u8, after_restore.body, parked_note) != null);

    const all_content = try flow.call("GET", "/admin/content", "");
    const filter_bar = "data-part=\"filter-bar\"";
    try std.testing.expect(std.mem.indexOf(u8, all_content.body, filter_bar) != null);
    const all_title = "<title>All content · Publr</title>";
    try std.testing.expect(std.mem.indexOf(u8, all_content.body, all_title) != null);
    try std.testing.expect(std.mem.indexOf(u8, all_content.body, ">Private views<") != null);
    const list_data = try flow.get_data("/admin/content?types=post");
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, list_data.body, .{});
    defer parsed.deinit();
    const envelope = parsed.value.object;
    try std.testing.expect(envelope.get("html") == null);
    const data = envelope.get("data").?.object;
    try std.testing.expectEqualStrings("/admin/content?types=post", data.get("address").?.string);
    try std.testing.expect(data.get("rows").?.array.items.len > 0);
    try std.testing.expect(data.get("columns").?.array.items.len > 0);
    try std.testing.expect(data.get("filters").?.array.items.len > 0);
    try std.testing.expectEqualStrings("Accept", list_data.header("Vary").?);
    try std.testing.expectEqualStrings("private, no-cache", list_data.header("Cache-Control").?);
    const typed = try flow.call("GET", "/admin/content?type=post&status=", "");
    try std.testing.expect(std.mem.indexOf(u8, typed.body, "<title>Post · Publr</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed.body, "data-part=\"filter-pill\"") != null);
    const view_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&name=Post+drafts&filters=type%3Dpost%26status%3Ddraft",
        .{csrf_token},
    );
    const view_created = try flow.call("POST", "/admin/views/create", view_body);
    const view_location = view_created.header("Location").?;
    const view_prefix = "/admin/content?view=";
    try std.testing.expect(std.mem.startsWith(u8, view_location, view_prefix));
    const view_page = try flow.call("GET", view_location, "");
    const view_title = "<title>Post drafts · Publr</title>";
    try std.testing.expect(std.mem.indexOf(u8, view_page.body, view_title) != null);
    try std.testing.expect(std.mem.indexOf(u8, view_page.body, ">Draft</span>") != null);
    const changed_path = try std.fmt.allocPrint(arena, "{s}&type=post&status=published", .{
        view_location,
    });
    const changed_view = try flow.call("GET", changed_path, "");
    const save_item = "Save changes to this view";
    try std.testing.expect(std.mem.indexOf(u8, changed_view.body, save_item) != null);
    const original_data = try flow.get_data(view_location);
    const unchanged = "\"view_changed\":false";
    try std.testing.expect(std.mem.indexOf(u8, original_data.body, unchanged) != null);
    const view_id = view_location[view_prefix.len..];
    const rename_path = try std.fmt.allocPrint(arena, "/admin/views/{s}/rename", .{view_id});
    const rename_body = try std.fmt.allocPrint(arena, "csrf={s}&name=Drafts+of+posts", .{
        csrf_token,
    });
    const renamed = try flow.call("POST", rename_path, rename_body);
    try std.testing.expectEqualStrings(view_location, renamed.header("Location").?);
    const view_save_path = try std.fmt.allocPrint(arena, "/admin/views/{s}/save", .{view_id});
    const view_save_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&filters=type%3Dpost%26status%3Dpublished",
        .{csrf_token},
    );
    _ = try flow.call("POST", view_save_path, view_save_body);
    const saved_view = try flow.call("GET", view_location, "");
    const saved_title = "<title>Drafts of posts · Publr</title>";
    try std.testing.expect(std.mem.indexOf(u8, saved_view.body, saved_title) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved_view.body, ">Published</span>") != null);
    const saved_data = try flow.get_data(view_location);
    try std.testing.expect(std.mem.indexOf(u8, saved_data.body, "\"view_changed\":false") != null);
    const delete_path = try std.fmt.allocPrint(arena, "/admin/views/{s}/delete", .{view_id});
    const delete_body = try std.fmt.allocPrint(arena, "csrf={s}", .{csrf_token});
    const deleted = try flow.call("POST", delete_path, delete_body);
    try std.testing.expectEqualStrings("/admin/content", deleted.header("Location").?);
    const gone = try flow.call("GET", view_location, "");
    try std.testing.expect(std.mem.indexOf(u8, gone.body, "There is no such page") != null);

    const taxonomy_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&name=Topics&handle=topics&description=&hierarchical=1&public=1",
        .{csrf_token},
    );
    const taxonomies = "/admin/structure/taxonomies";
    const taxonomy_created = try flow.call("POST", taxonomies ++ "/create", taxonomy_body);
    const taxonomy_location = taxonomy_created.header("Location").?;
    try std.testing.expectEqualStrings(taxonomies ++ "/topics/terms", taxonomy_location);
    const taxonomies_page = try flow.call("GET", "/admin/structure/taxonomies", "");
    try std.testing.expect(std.mem.indexOf(u8, taxonomies_page.body, "<title>Taxonomies") != null);
    try std.testing.expect(std.mem.indexOf(u8, taxonomies_page.body, ">Topics</a>") != null);
    const empty_terms = try flow.call("GET", "/admin/structure/taxonomies/topics/terms", "");
    try std.testing.expect(std.mem.indexOf(u8, empty_terms.body, "No terms yet") != null);
    const term_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&type=topics&name=Technology",
        .{csrf_token},
    );
    const term_created = try flow.call("POST", "/admin/terms/create", term_body);
    const term_location = term_created.header("Location").?;
    try std.testing.expect(std.mem.startsWith(u8, term_location, "/admin/terms/"));
    const term_page = try flow.call("GET", term_location, "");
    try std.testing.expect(std.mem.indexOf(u8, term_page.body, "name=\"parent\"") != null);
    const child_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&type=topics&name=Engineering&parent={s}",
        .{ csrf_token, term_location["/admin/terms/".len..] },
    );
    _ = try flow.call("POST", "/admin/terms/create", child_body);
    const terms_page = try flow.call("GET", "/admin/structure/taxonomies/topics/terms", "");
    try std.testing.expect(std.mem.indexOf(u8, terms_page.body, ">Technology</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, terms_page.body, ">Engineering</a>") != null);
    try std.testing.expect(has_class(terms_page.body, "pl-4"));
    // Ticked on the type's settings: a picker in the editor's sidebar, "Used by" on the
    // taxonomy's.
    const tick_body = try std.fmt.allocPrint(arena, "csrf={s}&taxonomy=topics", .{csrf_token});
    const ticked = try flow.call("POST", "/admin/types/post/taxonomies", tick_body);
    try std.testing.expectEqualStrings("/admin/types/post/settings", ticked.header("Location").?);
    const type_settings = (try flow.call("GET", "/admin/types/post/settings", "")).body;
    try std.testing.expect(std.mem.indexOf(u8, type_settings, "id=\"taxonomy-topics\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, type_settings, "value=\"topics\" checked") != null);
    const settings = (try flow.call("GET", taxonomies ++ "/topics/settings", "")).body;
    try std.testing.expect(std.mem.indexOf(u8, settings, "data-part=\"used-by\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, "/admin/types/post/settings") != null);
    const sidebar_post = (try flow.call("GET", "/admin/content/new?type=post", "")).body;
    const terms_part = "data-part=\"record-terms\"";
    try std.testing.expect(std.mem.indexOf(u8, sidebar_post, terms_part) != null);
    try std.testing.expect(std.mem.indexOf(u8, sidebar_post, "data-part=\"term-tree\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sidebar_post, "Engineering") != null);
    // Two terms: the tree alone. Past ten, a search box above it filters the tree.
    try std.testing.expect(std.mem.indexOf(u8, sidebar_post, "data-part=\"term-search\"") == null);

    for (0..9) |index| {
        const more_body = try std.fmt.allocPrint(
            arena,
            "csrf={s}&type=topics&name=Topic{d}",
            .{ csrf_token, index },
        );
        _ = try flow.call("POST", "/admin/terms/create", more_body);
    }

    const searchable = (try flow.call("GET", "/admin/content/new?type=post", "")).body;
    try std.testing.expect(std.mem.indexOf(u8, searchable, "data-part=\"term-search\"") != null);

    // A `terms` field of the form takes the taxonomy out of the sidebar.
    const topics_field = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=terms&parent=&name=themes&label=Themes&many=1&taxonomy=topics&next=finish",
        .{csrf_token},
    );
    const topics_added = try flow.call("POST", "/admin/types/post/fields/create", topics_field);
    try std.testing.expectEqualStrings("/admin/types/post", topics_added.header("Location").?);
    const with_topics = try flow.call("GET", "/admin/types/post", "");
    try std.testing.expect(std.mem.indexOf(u8, with_topics.body, "Terms (many) of topics") != null);
    const new_post = try flow.call("GET", "/admin/content/new?type=post", "");
    try std.testing.expect(std.mem.indexOf(u8, new_post.body, terms_part) == null);
    try std.testing.expect(std.mem.indexOf(u8, new_post.body, "id=\"field-themes-") != null);

    const logout_body = try std.fmt.allocPrint(arena, "csrf={s}", .{csrf_token});
    const signed_out = try flow.call("POST", "/admin/logout", logout_body);
    const after = try flow.call("GET", "/admin/content", "");
    // Signed out, the page asked for comes back after the next sign-in.
    const login = "/admin/login?return=/admin/content";

    try std.testing.expectEqualStrings(login, after.header("Location").?);

    // Signing out leaves a mark, so a trusted issuer does not sign them straight back in.
    var marked = false;

    for (signed_out.headers[0..signed_out.headers_len]) |header| {
        const mark = identity_module.signed_out_cookie_name ++ "=1";

        marked = marked or std.mem.startsWith(u8, header.value, mark);
    }

    try std.testing.expect(marked);

    var trusting = harness.ctx(.system);
    _ = try registry.SDK.dispatch(&trusting, @import("../operations/sign_on.zig").Configure, .{
        .issuer = "https://issuer.test",
        .public_key = "1111111111111111111111111111111111111111111111111111111111111111",
        .audience = "site",
    });

    flow.cookie = identity_module.signed_out_cookie_name ++ "=1";
    const stays = try flow.call("GET", "/admin/login", "");
    try std.testing.expectEqual(@as(u16, 200), stays.status.code());
    try std.testing.expect(std.mem.indexOf(u8, stays.body, "https://issuer.test/sign-on") != null);

    flow.cookie = "";
    const sent = try flow.call("GET", "/admin/login", "");
    const issuer = "https://issuer.test";

    try std.testing.expect(std.mem.startsWith(u8, sent.header("Location").?, issuer));
}

test "a settings set is a tab of General, saved live only after a guarded write" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var flow: Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);
    const locked = try flow.call("GET", "/admin/settings", "");
    try std.testing.expect(locked.header("Location") != null);
    _ = try flow.call(
        "POST",
        "/admin/setup",
        "email=ada%40example.com&display_name=Ada&password=correct+horse+battery",
    );
    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    const records = @import("../operations/record.zig");
    const content_type = @import("../model/content_type.zig");
    const website: content_type.Def = .{
        .handle = "website",
        .name = "Website",
        .kind = .settings,
        .title_field = "",
        .fields = &.{
            .{
                .name = "hero_title",
                .label = "Hero title",
                .kind = "text",
            },
            .{
                .name = "fees",
                .label = "Fee rows",
                .kind = "repeater",
                .fields = &.{
                    .{
                        .name = "label",
                        .label = "Label",
                        .kind = "string",
                    },
                },
            },
        },
    };
    try records.fixture.post_type(&system);
    _ = try registry.SDK.dispatch(&system, @import("../operations/settings.zig").Define, .{
        .definition = .{
            .name = website.handle,
            .label = website.name,
            .public = false,
            .fields = website.fields,
        },
    });
    const record = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "post",
        .document = .example_of("{\"title\":\"A post\"}"),
    });
    _ = try registry.SDK.dispatch(&system, records.Publish, .{
        .id = record.id,
    });
    const index = try flow.call("GET", "/admin/settings", "");
    try std.testing.expectEqualStrings("/admin/settings/system", index.header("Location").?);
    const page = try flow.call("GET", "/admin/settings/website", "");
    try std.testing.expectEqual(.ok, page.status);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "Hero title") != null);
    // General has it as a tab: reachable by clicking.
    const system_page = try flow.call("GET", "/admin/settings/system", "");
    const link = "href=\"/admin/settings/website\"";

    try std.testing.expect(std.mem.indexOf(u8, system_page.body, link) != null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "Fee rows") != null);
    const csrf = flow.csrf_of(page.body);
    _ = try flow.call(
        "POST",
        "/admin/content/create",
        "csrf=wrong&type=website&hero_title=Welcome+home",
    );
    const before = try registry.SDK.dispatch(&system, records.List, .{
        .type = "website",
    });
    try std.testing.expectEqual(@as(usize, 0), before.records.len);
    _ = try flow.call(
        "POST",
        "/admin/content/create",
        try std.fmt.allocPrint(arena, "csrf={s}&type=website&hero_title=Welcome+home", .{csrf}),
    );
    const after = try registry.SDK.dispatch(&system, records.List, .{
        .type = "website",
    });
    try std.testing.expectEqual(@as(usize, 1), after.records.len);
    // Saved is live: no draft, no Publish.
    try std.testing.expectEqualStrings("published", after.records[0].status);
    try std.testing.expect(!after.records[0].changed);
    const home = try registry.SDK.dispatch(&system, records.Get, .{
        .id = after.records[0].id,
    });
    try std.testing.expect(
        std.mem.indexOf(u8, (try home.document.to_text(arena)), "Welcome home") != null,
    );
    const content = try registry.SDK.dispatch(&system, records.List, .{});
    try std.testing.expectEqual(@as(usize, 1), content.records.len);
    try std.testing.expectEqualStrings(record.id, content.records[0].id);
    const all_content = try flow.call("GET", "/admin/content", "");
    try std.testing.expectEqual(.ok, all_content.status);
    try std.testing.expect(std.mem.indexOf(u8, all_content.body, record.id) != null);
    try std.testing.expect(std.mem.indexOf(u8, all_content.body, after.records[0].id) == null);
    const shown = try flow.call("GET", "/admin/settings/website", "");
    try std.testing.expect(std.mem.indexOf(u8, shown.body, "Welcome home") != null);
}

test "a long entry draws its items past the fold closed and answers their fields when opened" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var flow: Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);
    _ = try flow.call(
        "POST",
        "/admin/setup",
        "email=ada%40example.com&display_name=Ada&password=correct+horse+battery",
    );
    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    const records = @import("../operations/record.zig");
    const content_type = @import("../model/content_type.zig");
    const faq_type: content_type.Def = .{
        .handle = "faqpage",
        .name = "FAQ page",
        .fields = &.{
            .{
                .name = "title",
                .label = "Title",
                .kind = "string",
            },
            .{
                .name = "faq",
                .label = "Questions",
                .kind = "repeater",
                .fields = &.{
                    .{
                        .name = "question",
                        .label = "Question",
                        .kind = "string",
                    },
                },
            },
        },
    };
    _ = try registry.SDK.dispatch(&system, types.Create, .{
        .definition = faq_type,
    });

    var items: std.Io.Writer.Allocating = .init(arena);

    for (0..80) |index| {
        try items.writer.print("{s}{{\"question\":\"Q{d}\"}}", .{
            if (index == 0) "" else ",",
            index,
        });
    }

    const document = try std.fmt.allocPrint(arena, "{{\"title\":\"FAQ\",\"faq\":[{s}]}}", .{
        items.written(),
    });
    const record = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "faqpage",
        .document = try Json.from_text(arena, document),
    });
    const path = try std.fmt.allocPrint(arena, "/admin/content/{s}", .{record.id});
    const page = try flow.call("GET", path, "");
    try std.testing.expectEqual(.ok, page.status);

    // The title and items 0-48 make the fold's 50 fields; 49-58 are one line each, the
    // rest one run.
    const has = struct {
        fn in(html: []const u8, text: []const u8) bool {
            return std.mem.indexOf(u8, html, text) != null;
        }
    }.in;
    try std.testing.expect(has(page.body, "name=\"faq[48].question\""));
    try std.testing.expect(!has(page.body, "name=\"faq[49].question\""));
    try std.testing.expect(has(page.body, "name=\"faq[49]\""));
    try std.testing.expect(has(page.body, "name=\"faq[58]\""));
    try std.testing.expect(has(page.body, "name=\"faq[59+]\""));
    try std.testing.expect(!has(page.body, "name=\"faq[60]\""));

    // Opening an item past the fold: the browser posts its value and draws the fields the
    // server answers; a run answers its items as lines.
    const csrf = flow.csrf_of(page.body);
    const item = try std.fmt.allocPrint(
        arena,
        "csrf={s}&type=faqpage&path=faq%5B70%5D&value={s}",
        .{ csrf, try form_encoded(arena, "{\"question\":\"Q70\"}") },
    );
    const cells = try flow.call("POST", "/admin/content/cells", item);
    try std.testing.expectEqual(.ok, cells.status);
    try std.testing.expect(has(cells.body, "\"name\":\"faq[70].question\""));
    try std.testing.expect(has(cells.body, "\"value\":\"Q70\""));

    const run = try std.fmt.allocPrint(
        arena,
        "csrf={s}&type=faqpage&path=faq%5B59%2B%5D&value={s}",
        .{ csrf, try form_encoded(arena, "[{\"question\":\"Q59\"},{\"question\":\"Q60\"}]") },
    );
    const lines = try flow.call("POST", "/admin/content/cells", run);
    try std.testing.expectEqual(.ok, lines.status);
    try std.testing.expect(has(lines.body, "\"name\":\"faq[60]\",\"label\":\"Q60\""));

    // Drawn again by the server (a reshape), an item the browser opened stays open.
    const all_items = document["{\"title\":\"FAQ\",\"faq\":".len .. document.len - 1];
    const body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&title=FAQ&faq%5B0%2B%5D={s}&open=faq%5B70%5D&reshape=add%3Afaq",
        .{ csrf, try form_encoded(arena, all_items) },
    );
    const redrawn = try flow.call("POST", try std.fmt.allocPrint(arena, "{s}/save", .{path}), body);
    try std.testing.expectEqual(.ok, redrawn.status);
    try std.testing.expect(has(redrawn.body, "name=\"faq[70].question\" value=\"Q70\""));
    try std.testing.expect(has(redrawn.body, "name=\"open\" value=\"faq[70]\""));
    try std.testing.expect(has(redrawn.body, "name=\"faq[59+]\""));
    try std.testing.expect(has(redrawn.body, "name=\"faq[71+]\""));
}

fn form_encoded(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    std.debug.assert(text.len > 0);

    var out: std.ArrayList(u8) = .empty;

    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            try out.append(arena, byte);
        } else {
            try out.print(arena, "%{X:0>2}", .{byte});
        }
    }

    std.debug.assert(out.items.len >= text.len);

    return out.items;
}

test "settings and custom fields have isolated authoring and validated field forms" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var flow: Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);
    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    _ = try flow.call(
        "POST",
        "/admin/setup",
        "email=ada%40example.com&display_name=Ada&password=correct+horse+battery",
    );
    const empty = try flow.call("GET", "/admin/custom-fields", "");
    try std.testing.expect(std.mem.indexOf(u8, empty.body, "No field groups yet") != null);
    const new_group = try flow.call("GET", "/admin/custom-fields/new", "");
    const group_csrf = flow.csrf_of(new_group.body);
    const group_body = try std.fmt.allocPrint(
        arena,
        "csrf={s}&name=Author+details&handle=user&active=on&" ++
            "location.0.0.field=destination&location.0.0.value=user",
        .{group_csrf},
    );
    const group_created = try flow.call("POST", "/admin/custom-fields/create", group_body);
    try std.testing.expectEqualStrings(
        "/admin/custom-fields/user",
        group_created.header("Location").?,
    );
    const fields_page = try flow.call("GET", "/admin/custom-fields/user", "");
    try std.testing.expectEqual(.ok, fields_page.status);
    const csrf = flow.csrf_of(fields_page.body);
    const field = try std.fmt.allocPrint(
        arena,
        "csrf={s}&kind=text&name=biography&label=Biography&next=finish",
        .{
            csrf,
        },
    );
    const created = try flow.call("POST", "/admin/custom-fields/user/fields/create", field);
    try std.testing.expectEqualStrings("/admin/custom-fields/user", created.header("Location").?);
    const saved = try flow.call("GET", "/admin/custom-fields/user", "");
    try std.testing.expect(std.mem.indexOf(
        u8,
        saved.body,
        "/admin/custom-fields/user/fields/biography",
    ) != null);
    const media = try flow.call("GET", "/admin/custom-fields/media", "");
    try std.testing.expect(std.mem.indexOf(u8, media.body, "Biography") == null);
    const invalid = try flow.call("GET", "/admin/custom-fields/settings", "");
    try std.testing.expect(invalid.status != .ok or std.mem.indexOf(
        u8,
        invalid.body,
        "NotFound",
    ) != null);
    const section = try std.fmt.allocPrint(arena, "csrf={s}&name=Brand&handle=brand", .{csrf});
    _ = try flow.call("POST", "/admin/structure/settings/create", section);
    const got = try registry.SDK.dispatch(&system, types.Get, .{
        .type = "brand",
    });
    try std.testing.expectEqual(
        @import("../model.zig").content_type.Kind.settings,
        got.definition.kind,
    );
    try std.testing.expect(!got.definition.public);
    const value_page = try flow.call("GET", "/admin/settings/brand", "");
    try std.testing.expectEqual(.ok, value_page.status);
    try std.testing.expect(std.mem.indexOf(u8, value_page.body, "/admin/settings/brand") != null);
    const entries = try registry.SDK.dispatch(
        &system,
        @import("../operations/record.zig").List,
        .{
            .type = "brand",
        },
    );
    try std.testing.expectEqual(@as(usize, 0), entries.records.len);
    _ = try flow.call("POST", "/admin/structure/settings/brand/fields/create", field);
    const value_form = try flow.call("GET", "/admin/settings/brand", "");
    try std.testing.expect(std.mem.indexOf(u8, value_form.body, "name=\"biography\"") != null);
    const filled = try flow.call("POST", "/admin/content/create", try std.fmt.allocPrint(
        arena,
        "csrf={s}&type=brand&biography=Our+story",
        .{csrf},
    ));
    try std.testing.expect(filled.header("Location") != null);
    const stored = try registry.SDK.dispatch(&system, @import("../operations/record.zig").List, .{
        .type = "brand",
    });
    try std.testing.expectEqual(@as(usize, 1), stored.records.len);
    const reopen = try flow.call("GET", "/admin/settings/brand", "");
    try std.testing.expect(std.mem.indexOf(u8, reopen.body, "Our story") != null);

    const types_page = try flow.call("GET", "/admin/types", "");
    try std.testing.expect(std.mem.indexOf(u8, types_page.body, "/admin/types/brand") == null);
    const cross = try flow.call(
        "POST",
        "/admin/types/brand/delete",
        try std.fmt.allocPrint(
            arena,
            "csrf={s}&force=1",
            .{
                csrf,
            },
        ),
    );
    try std.testing.expect(cross.header("Location") == null);
    _ = try registry.SDK.dispatch(&system, types.Get, .{
        .type = "brand",
    });
}

test "schema creation pages fit a fixed request arena with many field definitions" {
    const model = @import("../model.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var flow: Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);
    var system = harness.ctx(.system);
    system.arena = arena;
    try registry.SDK.bootstrap(&system);
    _ = try flow.call(
        "POST",
        "/admin/setup",
        "email=arena%40example.com&display_name=Arena&password=correct+horse+battery",
    );
    var fields: [model.field.fields_max]model.field.Def = undefined;

    for (&fields, 0..) |*field, index| {
        field.* = .{
            .name = try std.fmt.allocPrint(arena, "field_{d}", .{index}),
            .label = "A configurable field",
            .kind = "string",
        };
    }

    for (0..64) |index| {
        const def: model.content_type.Def = .{
            .handle = try std.fmt.allocPrint(arena, "type_{d}", .{index}),
            .name = "A configurable type",
            .fields = &fields,
        };
        _ = try registry.SDK.dispatch(&system, types.Create, .{
            .definition = def,
        });
    }
    // Same 4 MiB scratch budget as the HTTP server, reset for every request.
    const buffer = try arena.alloc(u8, 4 << 20);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);

    for ([_][]const u8{
        "/admin/structure/settings/new", "/admin/types/new",
        "/admin/components/new",         "/admin/structure/taxonomies/new",
    }) |path| {
        fixed.reset();
        flow.inner.arena = fixed.allocator();
        const page = try flow.call("GET", path, "");
        try std.testing.expectEqual(.ok, page.status);
        try std.testing.expect(std.mem.indexOf(u8, page.body, "Create and add") != null);
    }
}

/// An admin address no page answers: said inside the admin, with a way back, never a bare
/// "Not Found" (an agent's guess shown in the preview lands here too).
pub fn missing(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(std.mem.startsWith(u8, request.path(), "/admin"));
    std.debug.assert(ctx.user_data != null);

    var session = try require(request, response, ctx) orelse return;

    const nothing_here = try session.translated("Nothing in the admin lives at this address.", .{});
    const why = try session.translated(
        "It may have moved, or the link that led here was wrong.",
        .{},
    );

    try screen(&session, .not_found, views.Message, .{
        .heading = try session.translated("There is no such page", .{}),
        .text = try std.fmt.allocPrint(session.arena, "{s} {s}", .{ nothing_here, why }),
        .problems = &.{},
        .link_href = "/admin/content",
        .link_label = try session.translated("Go to Content", .{}),
    }, .{});
}

test {
    _ = drawn;
}
