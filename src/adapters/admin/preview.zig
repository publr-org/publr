//! `/admin/preview/...`: a record's page as it will read once published, and the site around
//! it, for whoever may edit it. Rendered on request and never written to the built site, which
//! holds live documents only.
//!
//! `GET :id` (`new?type=` for a record not saved yet) is the tab, for the signed-in editor: a
//! sandboxed frame on the record's page, and the editor's form, left in the tab's session
//! storage, posted into it, so a reload draws it again without asking to resend anything.
//! The frame's addresses are `/admin/preview/<pass>/site/<path>`: the pass (a signed, short
//! pass for this user and record) stands in for the session, which never reaches the frame,
//! and every link the page draws starts there, so browsing stays in the preview. The page is
//! the site's own markup and scripts, served with the site's sandbox policy: an opaque origin
//! that the session never reaches.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const record_operations = @import("../../operations/record.zig");
const identity_module = @import("../rest/identity.zig");
const shell = @import("../apps/shell.zig");
const hosts = @import("../../server/hosts.zig");
const page_module = @import("preview/page.zig");
const record_page = @import("record_page.zig");
const apps_public = @import("../apps/public.zig");
const Project = @import("../../server/project.zig").Project;

const Session = admin.Session;
const Response = admin.Response;

const back = "/admin/content";
const prefix = "/admin/preview/";
const site_segment = "/site";
const expired = "This preview has expired. Open it again from the editor.";

/// Where a record not saved yet is previewed; its type follows as `?type=`.
pub const new_path = "/admin/preview/new";

pub const routes_count: u32 = 3;

/// The tab's script: posts the form the editor left into the frame.
const holder = @embedFile("preview/holder.js");

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len < router.routes.len - routes_count);

    const before = router.routes_len;

    router.get("/admin/preview/:id", &tab);
    router.get("/admin/preview/:pass/site/*", &site);
    router.post("/admin/preview/:pass/site/*", &site);

    std.debug.assert(router.routes_len == before + routes_count);
}

/// The preview's tab: the record's page in a sandboxed frame, drawn from the form the editor
/// left in the tab's session storage, else from what is saved.
pub fn tab(request: *admin.Request, response: *Response, ctx: *admin.Context) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const id = try admin.param(&session, "id", back) orelse return;
    const user = session.ctx.caller.user_id() orelse {
        return admin.fail(&session, error.Forbidden, back);
    };
    const asked = admin.query_param(&session, "path");
    const kept = if (asked) |at| if (plain_path(at)) at else null else null;
    // A path may carry a query (`?variation=b&…`): its `&` written into the attribute as such.
    const own = kept orelse try own_path(&session, id) orelse {
        return response.text(.not_found, try session.translated("No page shows this record.", .{}));
    };
    const path = try with_view_as(&session, own);
    const project = session.project;
    const pass = identity_module.preview_pass(project, session.arena, id, user) catch {
        return response.text(.bad_request, try session.translated("No such record.", .{}));
    };
    var out: std.Io.Writer.Allocating = .init(session.arena);

    out.writer.print(
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">" ++
            "<title>Preview</title><style>:root{{color-scheme:light dark}}" ++
            "html,body{{margin:0;height:100%}}" ++
            "iframe{{display:block;border:0;width:100%;height:100%}}</style></head><body>" ++
            "<iframe name=\"publr-preview\" title=\"Preview\" sandbox=\"{s}\" " ++
            "data-page=\"{s}{s}{s}{s}{s}\"></iframe><script>{s}</script></body></html>",
        .{
            shell.sandbox,
            project.admin_path(),
            prefix,
            pass,
            site_segment,
            try std.mem.replaceOwned(u8, session.arena, path, "&", "&amp;"),
            holder,
        },
    ) catch return error.OutOfMemory;

    try response.set_header("Cache-Control", "no-store");

    return response.set_body(.ok, "text/html; charset=utf-8", out.written());
}

/// The page's address with the tab's `view_as`, when it names a valid who.
fn with_view_as(session: *Session, path: []const u8) admin.Error![]const u8 {
    std.debug.assert(path.len > 0);

    const access = @import("../../model/access.zig");
    const asked = admin.query_param(session, "view_as") orelse return path;

    if (!access.valid_who(asked)) {
        return path;
    }

    const mark: []const u8 = if (std.mem.indexOfScalar(u8, path, '?') == null) "?" else "&";

    return std.mem.concat(session.arena, u8, &.{ path, mark, "view_as=", asked }) catch {
        return error.OutOfMemory;
    };
}

/// `?view_as=` on a preview's address: `anyone`, `signed_in` (signed in without access),
/// `role:<name>` or `person:<user id>`. Unsigned: it only ever narrows what the pass's
/// holder reads.
fn view_as_of(
    arena: std.mem.Allocator,
    request: *const admin.Request,
) ?@import("../../model/access.zig").Reader {
    std.debug.assert(request.path().len > 0);

    const access = @import("../../model/access.zig");
    const asked = admin.Form.query_param(arena, request.query(), "view_as") orelse return null;
    const who = access.Who.parse(asked) orelse return null;

    return switch (who) {
        .anyone => .{},
        .signed_in => .{
            .user_id = "view_as",
        },
        .role => |name| .{
            .user_id = "view_as",
            .roles = &.{name},
        },
        .person => |id| .{
            .user_id = id,
        },
        // Someone holding a plugin's key (`subscriptions:gold`), not signed in.
        .held => .{
            .held = arena.dupe([]const u8, &.{asked}) catch return null,
        },
        // Who a field or a rule opens to is decided per record: view as the person instead.
        .field, .rule => null,
    };
}

/// A page address the tab may put back in its frame: a path (with its query), without anything
/// that would break out of the attribute it is written into; `&` is escaped there.
fn plain_path(path: []const u8) bool {
    std.debug.assert(path.len <= 64 << 10);
    std.debug.assert(prefix.len > 0);

    if (path.len == 0 or path.len > 1024 or path[0] != '/') {
        return false;
    }

    return std.mem.indexOfAny(u8, path, "\"'<> \t\r\n\\") == null;
}

/// The record's own page inside the project: a saved one's by its edit copy, a new one's by
/// the type the editor names.
fn own_path(session: *Session, id: []const u8) admin.Error!?[]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;

    if (std.mem.eql(u8, id, "new")) {
        const handle = admin.query_param(session, "type") orelse return null;

        const page = try record_page.previewed(session, .{
            .handle = handle,
        }, "") orelse return null;

        return try record_page.path_of(session.project, arena, page, null);
    }

    const got = registry.SDK.dispatch(&session.ctx, record_operations.Get, .{
        .id = id,
        .purpose = .edit,
    }) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
    const record = got.record;

    const page = try record_page.previewed(session, .{
        .handle = record.type,
        .app = record.app,
        .id = record.id,
    }, "") orelse return null;

    return try record_page.path_of(session.project, arena, page, record.slug);
}

/// A page of the site in preview mode, for whoever holds the pass: the session never reaches
/// the sandboxed frame, so the pass is the only way in, and it opens nothing but this.
pub fn site(request: *admin.Request, response: *Response, ctx: *admin.Context) admin.Error!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    const project = Project.of(ctx);
    const arena = ctx.arena;
    const pass = request.param("pass") orelse return response.text(.not_found, "Not Found");
    const opened = identity_module.identify_preview(project, arena, pass) orelse {
        return response.text(.forbidden, expired);
    };
    const base = try std.fmt.allocPrint(arena, "{s}{s}{s}{s}", .{
        project.admin_path(),
        prefix,
        pass,
        site_segment,
    });
    const at = std.mem.indexOf(u8, request.path(), site_segment) orelse {
        return response.text(.not_found, "Not Found");
    };
    const rest = request.path()[at + site_segment.len ..];

    // The app's own files (its logo, scripts, styles) as the site serves them: the page drawn
    // here asks for them under this preview's base, and a `[slug]` route would take them for
    // a page. The preview is sandboxed, with no session to follow a redirect into the admin.
    if (try public_file(project, request, response, ctx, rest)) {
        return;
    }

    const posting = request.method() == .post;
    var form: ?admin.Form = if (posting) admin.Form.parse(arena, request.body) else null;
    const drawn = page_module.draw(.{
        .project = project,
        .arena = arena,
        .request = request,
        .caller = opened.caller,
        .record = opened.record,
        .path = if (rest.len == 0) "/" else rest,
        .base = base,
        .form = if (form) |*posted| posted else null,
        .view_as = view_as_of(arena, request),
    }) catch |err| {
        std.log.debug("preview {s}: {s}", .{ request.path(), @errorName(err) });

        return response.text(.internal_server_error, "The page could not be drawn.");
    };

    return switch (drawn) {
        .page => |html| sealed(request, response, html),
        .file => |address| response.redirect(.found, address),
        .missing => response.text(.not_found, "There is no such page in the preview."),
    };
}

/// A file of the app `rest` falls in, from its `public/` folder; false when there is none,
/// or `rest` names no file (no extension), for the page to be drawn.
fn public_file(
    project: *const Project,
    request: *admin.Request,
    response: *Response,
    ctx: *admin.Context,
    rest: []const u8,
) admin.Error!bool {
    const method = request.method();

    if (rest.len < 2 or rest[0] != '/' or (method != .get and method != .head)) {
        return false;
    }

    const path = rest[0 .. std.mem.indexOfScalar(u8, rest, '?') orelse rest.len];
    const last = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse 0) + 1 ..];

    if (std.mem.indexOfScalar(u8, last, '.') == null) {
        return false;
    }

    const target = project.resolve(request.header("host") orelse "", path) orelse return false;

    // Dropped error: a file the app cannot serve is drawn as a page, as before.
    return apps_public.serve(target.app, target.path, request, response, ctx) catch |err| {
        std.log.debug("preview file {s}: {t}", .{ path, err });

        return false;
    };
}

fn sealed(request: *const admin.Request, response: *Response, html: []const u8) admin.Error!void {
    std.debug.assert(html.len > 0);
    std.debug.assert(shell.policy.len > 0);

    // A branch on this machine has a port of its own, so the review in its base, which frames
    // this preview, is another origin; on a host a copy's admin is under its base's.
    const here = hosts.host_on_this_machine(request.header("host") orelse "");

    try response.set_header(
        "Content-Security-Policy",
        if (here) shell.policy ++ " http://admin.localhost:*" else shell.policy,
    );
    try response.set_header("Cache-Control", "no-store");
    try response.set_header("X-Robots-Tag", "noindex");

    return response.set_body(.ok, "text/html; charset=utf-8", html);
}
