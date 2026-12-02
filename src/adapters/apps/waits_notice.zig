//! Under `--dev`, a page that waited on an outside server while drawn says so in its corner,
//! with a link to Site Health › Outside waits; never on a site's production pages, and gone
//! once its cases are kept as they are.
const std = @import("std");
const waits = @import("../../operations/health/waits.zig");
const identity_module = @import("../rest/identity.zig");
const Project = @import("../../server/project.zig").Project;
const App = @import("state.zig").App;

const notice_template =
    \\<aside data-publr-waits style="position:fixed;left:12px;bottom:12px;z-index:2147483647;
    \\max-width:360px;padding:10px 12px;border-radius:8px;background:#fff7ed;color:#7c2d12;
    \\border:1px solid #fdba74;font:13px/1.4 system-ui,sans-serif;box-shadow:0 2px 8px #0002">
    \\This page waited on another server while Publr drew it ({d} open {s}).
    \\<a href="{s}{s}/admin/health/waits" style="color:inherit;text-decoration:underline">See Site
    \\Health</a></aside>
;

/// `html` with the notice before `</body>` when the app runs under `--dev` and the page has
/// open cases; `html` as it is otherwise.
pub fn with_notice(
    arena: std.mem.Allocator,
    project: *const Project,
    app: *const App,
    page: []const u8,
    html: []const u8,
) []const u8 {
    std.debug.assert(page.len > 0);

    if (!app.options.dev) {
        return html;
    }

    var ctx = identity_module.context(project, arena, .anonymous);
    const open = waits.open(&ctx, app.spec.name, page) catch return html;

    if (open == 0) {
        return html;
    }

    const at = std.mem.lastIndexOf(u8, html, "</body>") orelse html.len;
    const cases: []const u8 = if (open == 1) "case" else "cases";

    const notice = std.fmt.allocPrint(arena, notice_template, .{
        open,
        cases,
        project.admin_origin,
        project.admin_path(),
    }) catch return html;

    return std.mem.concat(arena, u8, &.{ html[0..at], notice, html[at..] }) catch html;
}
