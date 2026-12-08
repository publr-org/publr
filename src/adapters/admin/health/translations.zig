//! Settings › Health › Translations: how much of each domain's messages (the core's,
//! each plugin's) a language covers, the missing ones as a `.pot`. Each domain's words are
//! its own translation plugin's, so no two translations of a message disagree.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const page_tabs = @import("../page_tabs.zig");
const translations = @import("../../../operations/health/translations.zig");
const coverage = @import("../../../operations/health/coverage.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const back = "/admin/health";

/// Health › Translations: every language over every domain.
pub fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;

    // Every language over every domain: as many as the running server holds, a page a call.
    var covered: std.ArrayList(coverage.Covered) = .empty;
    var after: []const u8 = "";

    while (covered.items.len < coverage_rows_max) {
        const page_of = registry.SDK.dispatch(&session.ctx, coverage.Coverage, .{
            .after = after,
        }) catch |err| return admin.fail(&session, err, back);

        try covered.appendSlice(session.arena, page_of.coverage);
        after = page_of.next;

        if (after.len == 0) {
            break;
        }
    }

    try admin.screen(&session, .ok, views.HealthTranslations, .{
        .tabs = try page_tabs.of(
            views.HealthTranslations.TabsItem,
            &page_tabs.health,
            &session,
            "/admin/health/translations",
        ),
        .coverage = try coverage_of(&session, covered.items),
    }, .{});
}

const Covered = views.HealthTranslations.CoverageItem;

/// The coverage rows the tab shows at most: every language (64) over many domains.
const coverage_rows_max: u32 = 64 * 64;

fn coverage_of(session: *Session, listed: []const coverage.Covered) Error![]const Covered {
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const out = try arena.alloc(Covered, listed.len);

    for (listed, out) |covered, *row| {
        const share = if (covered.total == 0) 100 else covered.translated * 100 / covered.total;
        const untranslated = covered.total - covered.translated;

        row.* = .{
            .label = covered.label,
            .domain = if (std.mem.eql(u8, covered.domain, "publr")) "Publr" else covered.domain,
            .translated = @floatFromInt(covered.translated),
            .total = @floatFromInt(covered.total),
            .share = try std.fmt.allocPrint(arena, "{d}%", .{share}),
            .providers = try std.mem.join(arena, ", ", covered.providers),
            .missing_href = if (untranslated == 0)
                ""
            else
                try std.fmt.allocPrint(arena, "{s}/translations/missing?locale={s}&domain={s}", .{
                    back,
                    covered.locale,
                    covered.domain,
                }),
        };
    }

    return out;
}

/// The messages a language misses in one domain, as a `.pot` to download.
pub fn missing(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const locale = admin.query_param(&session, "locale") orelse "";
    const domain = admin.query_param(&session, "domain") orelse "";
    const listed = registry.SDK.dispatch(&session.ctx, translations.MissingTranslations, .{
        .locale = locale,
        .domain = domain,
    }) catch |err| return admin.fail(&session, err, back ++ "/translations");
    const name = try std.fmt.allocPrint(session.arena, "attachment; filename=\"{s}-{s}.pot\"", .{
        domain,
        locale,
    });

    try response.set_body(.ok, "text/plain; charset=utf-8", listed.template);
    try response.set_header("Content-Disposition", name);
}
