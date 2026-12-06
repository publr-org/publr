//! `<mount>/_app/vault…`: what a page needs for files sealed on the sender's own device, the
//! vaults that are end to end (`publr.vault.define(.{ .encrypted = .end_to_end })`).
//!
//! - `vault.js`: the sealing script. A page whose form sends such a file includes it; it seals
//!   each file in the browser before the form is sent and hands the person its key to keep.
//! - `vault`: the page where a person opens their sealed files with that key.
//! - `vault/fields?operation=<name>`: which of an operation's file fields are sealed so.
//! - `vault/files?holder=<hex>`: the files sealed for a key, by the holder only that key gives.
const std = @import("std");
const http = @import("../../lib/http.zig");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const uploads = @import("../../sdk/uploads.zig");
const library = @import("../../operations/media/library.zig");
const media_base = @import("../../sdk/media_base.zig");
const identity = @import("../rest/identity.zig");
const Project = @import("../../server/project.zig").Project;

const script = @embedFile("vault.js");
const page = @embedFile("vault.html");

/// `path` is what follows `/_app/`; false when it is none of the vault's.
pub fn serve(
    path: []const u8,
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
) !bool {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(path.len > 0);

    if (std.mem.eql(u8, path, "vault.js")) {
        try response.set_header("Cache-Control", "public, max-age=3600");
        try response.set_body(.ok, "text/javascript; charset=utf-8", script);
        return true;
    }

    if (std.mem.eql(u8, path, "vault")) {
        try response.set_header("Cache-Control", "no-store");
        try response.set_header("Content-Security-Policy", "default-src 'self'; " ++
            "script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; " ++
            "img-src 'self' blob:; frame-src blob:; object-src blob:");
        try response.set_body(.ok, "text/html; charset=utf-8", page);
        return true;
    }

    if (std.mem.eql(u8, path, "vault/fields")) {
        try fields(request, response, ctx);
        return true;
    }

    if (std.mem.eql(u8, path, "vault/files")) {
        try held(request, response, ctx);
        return true;
    }

    return false;
}

const Field = struct {
    field: []const u8,
    end_to_end: bool,
    max_size: u64,
};

fn fields(request: *http.Request, response: *http.Response, ctx: *http.Context) !void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .get or request.method() == .head);

    const project = Project.of(ctx);
    const asked = http.Form.query_param(ctx.arena, request.query(), "operation") orelse "";
    const name = if (std.mem.startsWith(u8, asked, "app.")) asked["app.".len..] else asked;
    var sdk_ctx = identity.context(project, ctx.arena, .system);
    const rules = if (name.len > 0) uploads.rules_of(registry.SDK, &sdk_ctx, name) else &.{};
    const listed = try ctx.arena.alloc(Field, rules.len);

    for (rules, listed) |rule, *field| {
        const kind = library.media_type(&sdk_ctx, rule.type) catch null;
        const into = if (kind) |found| found.def.vault else null;

        field.* = .{
            .field = rule.field,
            .end_to_end = into != null and into.?.encrypted == .end_to_end,
            .max_size = rule.max_size,
        };
    }

    try response.set_header("Cache-Control", "no-store");
    try response.json(.ok, listed);
}

const Listed = struct {
    url: []const u8,
    size: i64,
    created_at: i64,
};

fn held(request: *http.Request, response: *http.Response, ctx: *http.Context) !void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .get or request.method() == .head);

    const project = Project.of(ctx);
    const holder = http.Form.query_param(ctx.arena, request.query(), "holder") orelse "";

    try response.set_header("Cache-Control", "no-store");

    if (holder.len != 32) {
        return response.json(.bad_request, .{
            .@"error" = "Invalid",
            .message = "Bring the key the file was sealed with.",
        });
    }

    for (holder) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) {
            return response.json(.bad_request, .{
                .@"error" = "Invalid",
                .message = "Bring the key the file was sealed with.",
            });
        }
    }

    var sdk_ctx = identity.context(project, ctx.arena, .system);
    const rows = try store.media.held_by(sdk_ctx.db, ctx.arena, holder);
    const listed = try ctx.arena.alloc(Listed, rows.len);

    for (rows, listed) |row, *item| {
        item.* = .{
            .url = try media_base.url(&sdk_ctx, row.storage_key),
            .size = row.size,
            .created_at = row.created_at,
        };
    }

    try response.json(.ok, listed);
}
