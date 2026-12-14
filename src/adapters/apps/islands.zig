//! `<mount>/_islands/<key>`: one fragment per (component, props) a call site declared. A static
//! island is the file the build wrote, cacheable, cookieless and CORS-open; a dynamic one
//! is rendered per request, refuses cross-site fetches, is `no-store` and varies by cookie.
//! `<mount>/_islands/?keys=a,b,c` answers several dynamic fragments in one response.

const std = @import("std");
const visitor = @import("visitor.zig");
const framed = @import("framed.zig");
const http = @import("../../lib/http.zig");
const db = @import("../../lib/db.zig");
const sdk = @import("../../sdk.zig");
const apps_adapter = @import("../apps.zig");
const context_module = @import("context.zig");
const pages = @import("pages.zig");
const delivery = @import("delivery.zig");
const middleware = @import("middleware.zig");
const edge = @import("edge.zig");
const build = @import("build.zig");
const Project = @import("../../server/project.zig").Project;
const identity_module = @import("../rest/identity.zig");
const App = @import("state.zig").App;
const Place = @import("../../model/dimension.zig").Place;
const Island = @import("../../template.zig").Island;

const Request = http.Request;
const Response = http.Response;
const HttpContext = http.Context;
const Context = context_module.Context;

pub const islands_prefix = context_module.islands_prefix;
pub const batch_keys_max: u32 = 32;

/// `<mount>/_islands/<key>` of the app `target` names, after the app's middleware.
pub fn island(
    project: *const Project,
    target: Project.Target,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
) anyerror!void {
    std.debug.assert(std.mem.startsWith(u8, target.path, islands_prefix));
    std.debug.assert(ctx.user_data != null);

    const app = target.app;

    if (try middleware.answer(project, app, target.path, ctx.arena, request, response)) {
        return;
    }

    if (!app.build_ready) {
        return pages.unavailable(response, "");
    }

    if (app.program == null or request.method() != .get and request.method() != .head) {
        try apps_adapter.serve_as(response, app, .memory);

        return response.text(.not_found, "Not Found");
    }

    const key = target.path[islands_prefix.len..];

    if (key.len == 0) {
        if (http.Form.query_param(ctx.arena, request.query(), "keys")) |keys| {
            return batch(app, project, target.place, request, response, ctx, keys);
        }
    }

    const found = app.pages().find_island(key) orelse {
        // Bare `/_islands/` is the batch's path: a cache that ignores the query must never
        // keep a 404 there in place of the batches.
        try apps_adapter.serve_as(response, app, if (key.len == 0) .render else .memory);

        return response.text(.not_found, "Not Found");
    };

    const door = try delivery.door(project, ctx.arena, request, response);

    if (door == .refused) {
        return;
    }

    if (door == .private) {
        return private_island(app, project, target.place, request, response, ctx, found);
    }

    if (found.dynamic) {
        return dynamic_island(app, project, target.place, request, response, ctx, found);
    }

    return static_island(app, project, target.place, key, request, response, ctx, found);
}

/// A public, static island: the built file when the last build wrote it, else rendered now.
fn static_island(
    app: *App,
    project: *const Project,
    place: Place,
    key: []const u8,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
    found: *const Island,
) anyerror!void {
    std.debug.assert(!found.dynamic);
    std.debug.assert(app.build_ready);

    try response.set_header("Access-Control-Allow-Origin", "*");

    const main = place.code.len == 0;
    var built = if (main) build.built_island(app, ctx.arena, key) else null;

    // Not built yet (served on demand, or dropped after a change): built on this fetch.
    if (built == null and main and app.output != null and !db.held(project.connection)) {
        app.built_at = sdk.context.wall_clock_ms(project.io);

        if (build.render_island(app, project, found, .always)) |made| {
            if (made.wrote) built = build.built_island(app, ctx.arena, key);
        } else |err| {
            std.log.warn("island {s}: not built on its fetch: {t}", .{ key, err });
        }
    }

    if (built) |html| {
        const cache: apps_adapter.Cache = .{
            .max_age = found.max_age,
        };
        const url = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ islands_prefix, key });

        try edge.tag(response, app, ctx.arena, url);

        const kind = "text/html; charset=utf-8";

        return apps_adapter.serve_file(request, response, app, .ok, kind, html, cache);
    }

    try apps_adapter.serve_as(response, app, .render);

    const html = try pages.render_fragment(ctx.arena, app, found, .{
        .arena = ctx.arena,
        .project = project,
        .app = app,
        .request = request,
        .place = place,
    });

    try response.set_body(.ok, "text/html; charset=utf-8", html);
}

/// A dynamic island: rendered for this visitor, same-site only, never kept.
fn dynamic_island(
    app: *App,
    project: *const Project,
    place: Place,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
    found: *const Island,
) anyerror!void {
    std.debug.assert(found.dynamic);
    std.debug.assert(ctx.user_data != null);

    if (cross_site(request)) {
        return response.text(.forbidden, "Forbidden");
    }

    try apps_adapter.serve(response, app, .render, .{
        .max_age = found.max_age,
    });
    try response.set_header("Vary", "Cookie");

    const identity = try identity_module.identify_on_site(request, ctx.arena, project);
    const now_ms = sdk.context.wall_clock_ms(project.io);

    identity_module.repair_hint(project, request, response, ctx.arena, &identity, now_ms);

    var watched: context_module.Watched = .{
        .deps = .{
            .arena = ctx.arena,
            .app = app.spec.name,
        },
        .revision = app.index.revision() catch 0,
    };
    const html = try pages.render_fragment(ctx.arena, app, found, .{
        .arena = ctx.arena,
        .project = project,
        .app = app,
        .request = request,
        .place = place,
        .deps = &watched.deps,
        .watched = &watched,
        .live = true,
        .caller = try Context.caller_of(project, app, ctx.arena, request),
        .visitor_id = try visitor.ensure(project, request, response, ctx.arena),
    });

    // Still waiting for an answer: never kept, whatever its `cache` says.
    if (watched.waiting) {
        try delivery.keep_private(response);
    }

    return response.set_body(.ok, "text/html; charset=utf-8", html);
}

/// One `<template patchfor>` per key it recognises, the strictest policy of anything that
/// can be in it. Unknown keys are skipped.
fn batch(
    app: *App,
    project: *const Project,
    place: Place,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
    keys: []const u8,
) anyerror!void {
    std.debug.assert(keys.len > 0);
    std.debug.assert(ctx.user_data != null);

    if (cross_site(request)) {
        return response.text(.forbidden, "Forbidden");
    }

    const door = try delivery.door(project, ctx.arena, request, response);

    if (door == .refused) {
        return;
    }

    const caller = try Context.caller_of(project, app, ctx.arena, request);
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    // One id for the whole batch: the first dynamic island sets it, the rest reuse it.
    var visitor_id: []const u8 = "";
    var asked = std.mem.splitScalar(u8, keys, ',');
    var wanted: u32 = 0;
    // An island still waiting for an answer keeps the whole batch out of every cache.
    var any_waiting = false;

    while (asked.next()) |key| {
        if (key.len == 0) {
            continue;
        }

        wanted += 1;

        if (wanted > batch_keys_max) {
            break;
        }

        const found = app.pages().find_island(key) orelse continue;

        if (found.dynamic and visitor_id.len == 0) {
            visitor_id = try visitor.ensure(project, request, response, ctx.arena);
        }

        const built = if (found.dynamic or place.code.len > 0)
            null
        else
            build.built_island(app, ctx.arena, key);
        // Each dynamic island tells what it read, as when it is asked alone: a `follow`
        // placeholder answered in a batch follows it too.
        const watched = try ctx.arena.create(context_module.Watched);

        watched.* = .{
            .deps = .{
                .arena = ctx.arena,
                .app = app.spec.name,
            },
            .revision = app.index.revision() catch 0,
        };

        const html = built orelse try pages.render_fragment(ctx.arena, app, found, .{
            .arena = ctx.arena,
            .project = project,
            .app = app,
            .request = request,
            .place = place,
            .deps = if (found.dynamic) &watched.deps else null,
            .watched = if (found.dynamic) watched else null,
            .live = found.dynamic,
            .caller = if (found.dynamic) caller else .anonymous,
            .visitor_id = if (found.dynamic) visitor_id else "",
        });

        any_waiting = any_waiting or (found.dynamic and watched.waiting);

        try out.writer.writeAll(html);
    }

    if (wanted == 0) {
        // Never kept: it shares its path, `/_islands/`, with every batch.
        try apps_adapter.serve_as(response, app, .render);

        return response.text(.not_found, "Not Found");
    }

    try apps_adapter.serve_as(response, app, .render);
    try response.set_header("Vary", "Cookie");
    try response.set_body(.ok, "text/html; charset=utf-8", out.written());

    if (door == .private or any_waiting) {
        try delivery.keep_private(response);
    }
}

/// An island a gate made private: rendered now for this visitor, never from the built file
/// a shared cache might hold, and kept private.
fn private_island(
    app: *App,
    project: *const Project,
    place: Place,
    request: *Request,
    response: *Response,
    ctx: *HttpContext,
    found: *const Island,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(found.key.len > 0);

    try apps_adapter.serve_as(response, app, .render);

    const html = try pages.render_fragment(ctx.arena, app, found, .{
        .arena = ctx.arena,
        .project = project,
        .app = app,
        .request = request,
        .place = place,
        .live = found.dynamic,
        .caller = if (found.dynamic)
            try Context.caller_of(project, app, ctx.arena, request)
        else
            .anonymous,
    });

    try delivery.keep_private(response);
    try response.set_body(.ok, "text/html; charset=utf-8", html);
}

fn cross_site(request: *const Request) bool {
    std.debug.assert(request.path().len > 0);
    std.debug.assert(islands_prefix.len > 1);

    const from = request.header("sec-fetch-site") orelse return false;

    // The administrator's frame, as a visitor (`framed.zig`).
    if (framed.from_frame(request)) {
        return false;
    }

    return std.mem.eql(u8, from, "cross-site");
}
