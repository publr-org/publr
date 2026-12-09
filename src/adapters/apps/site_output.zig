//! What plugins add to every page (`sdk/site_output.zig`), for the page this context draws:
//! its facts as Publr knows them, the pieces asked once a render, written before `</head>`
//! and `</body>`.
const std = @import("std");
const site_output = @import("../../sdk/site_output.zig");
const engine = @import("../../template.zig");
const Context = @import("context.zig").Context;

/// The pieces for the page `ctx` draws, asked of the providers once a render; nothing for a
/// fragment, which has no head or body of its own.
pub fn output_of(ctx: *const Context) !site_output.Output {
    std.debug.assert(ctx.app.spec.name.len > 0);

    const page = ctx.page orelse return .{};

    if (ctx.memo) |memo| {
        if (memo.site_output) |read| {
            return read;
        }
    }

    // Built, the page follows which scripts are approved.
    if (ctx.deps) |deps| {
        deps.record_key(@import("../../sdk/site_scripts.zig").dependency_key);
    }

    var sdk_ctx = ctx.sdk_context();
    const output = try site_output.collect(&sdk_ctx, try page_of(ctx, page));

    // Built, the page says which scripts it carries: the admin lists a script's pages.
    if (ctx.deps) |deps| {
        const site_scripts = @import("../../sdk/site_scripts.zig");

        for (output.scripts) |placed| {
            const key = try site_scripts.page_key(ctx.arena, placed.plugin, placed.script.name);

            deps.record_key(key);
        }
    }

    if (ctx.memo) |memo| {
        memo.site_output = output;
    }

    return output;
}

/// The facts a provider decides on: the app, the path, the language, the record a page
/// under `content/` shows, whether it is the not-found page.
fn page_of(ctx: *const Context, page: *const engine.Template) !site_output.Page {
    std.debug.assert(page.compiled);

    const pages = ctx.app.pages();
    const not_found = if (pages.error_404) |index| &pages.templates[index] == page else false;
    var out: site_output.Page = .{
        .app = ctx.app.spec.name,
        .path = "/404",
        .language = ctx.place.code,
        .not_found = not_found,
    };

    if (not_found) {
        return out;
    }

    const route = ctx.route orelse return out;

    out.path = if (ctx.params.slug) |slug|
        try engine.substitute(ctx.arena, route.pattern, slug)
    else
        route.pattern;

    if (ctx.shown) |entry| {
        out.type = entry.type;
        out.record = entry.id;
        out.title = entry.title;

        return out;
    }

    const type_id = @import("build.zig").entry_type_of(page) orelse return out;
    const slug = ctx.params.slug orelse return out;
    const entry = ctx.entry(type_id, slug) catch |err| switch (err) {
        error.EntryNotFound => return out,
        else => return err,
    };

    // A record this reader may not read stands in with no id or title: the page shows none.
    if (entry.restricted) {
        return out;
    }

    out.type = entry.type;
    out.record = entry.id;
    out.title = entry.title;

    std.debug.assert(out.path.len > 0);

    return out;
}

/// The meta tags, links and JSON-LD, before `</head>`.
pub fn write_head(ctx: *const Context, writer: *std.Io.Writer) !void {
    std.debug.assert(ctx.app.spec.name.len > 0);

    try site_output.write_head(writer, (try output_of(ctx)).pieces);
}

/// The markup, before `</body>`.
pub fn write_end(ctx: *const Context, writer: *std.Io.Writer) !void {
    std.debug.assert(ctx.app.spec.name.len > 0);

    try site_output.write_end(ctx.arena, writer, try output_of(ctx));
}
