//! A site arriving: `serve --arriving` in a folder that has no database yet. Until the site
//! is in, the server answers with its arrival page alone (the admin's files, the page, the
//! move's record), reading the move from `.publr/arriving.json`, which whoever fills the
//! site writes: the command on this computer, or a move from another machine through
//! `POST /api/arriving` with the arrival token whose hash the file holds. Once the record
//! says `ready` and the database is there, the caller serves the site on the same port.
//! Nothing is swapped under a running site: an arriving server never had a database.

const std = @import("std");
const http = @import("../lib/http.zig");
const admin = @import("../adapters/admin.zig");
const assets = @import("../adapters/admin/assets.zig");

const Error = http.Error;
const Request = http.Request;
const Response = http.Response;
const Context = http.Context;

/// Where the move's record is, from the site's folder.
pub const record_path = ".publr/arriving.json";
pub const record_route = "/admin/arriving.json";
pub const report_route = "/api/arriving";
/// How long one wait for requests lasts before the record is read again.
const tick_ms: i32 = 250;
/// The most a record may weigh: a handful of numbers and words.
const record_bytes_max: u32 = 64 * 1024;
const token_hash_len: u32 = std.crypto.hash.sha2.Sha256.digest_length * 2;

pub const Ended = enum { arrived, stopped };

/// What the handlers read: where the record and the database are.
const Arrival = struct {
    io: std.Io,
    record: []const u8,
    database: []const u8,
};

/// Serves the arrival page on `options`' port until the site has arrived (`arrived`, the
/// port free again) or the server is told to stop (`stopped`). `folder` is the site's,
/// `db_path` where its database will be.
pub fn wait(
    gpa: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    db_path: []const u8,
    options: http.Options,
) !Ended {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(options.port > 0);

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const record = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ folder, record_path });
    var arrival: Arrival = .{
        .io = io,
        .record = record,
        .database = db_path,
    };

    var listener = try http.App.init(gpa, options);
    defer listener.deinit();

    listener.user_data = &arrival;

    const router = listener.router();
    router.get(assets.prefix ++ "*", &files);
    router.get(record_route, &read);
    router.post(report_route, &report);
    router.get("/*", &page);

    std.debug.print("publr: arriving on http://127.0.0.1:{d}: the site is not here yet\n", .{
        try listener.bound_port(),
    });
    try listener.enable_shutdown_signals();

    while (listener.engine.phase != .stopped) {
        try listener.engine.tick(tick_ms);

        if (listener.engine.phase == .running and arrived(&arrival)) {
            listener.engine.stop();

            // Let the last answers go out, then free the port for the site's own server.
            while (listener.engine.phase != .stopped) {
                try listener.engine.tick(tick_ms);
            }

            return .arrived;
        }
    }

    return .stopped;
}

/// The record says `ready` and the database is in place.
fn arrived(arrival: *const Arrival) bool {
    std.debug.assert(arrival.record.len > 0);

    var buffer: [record_bytes_max]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(arrival.io, arrival.record, &buffer) catch return false;
    const ready = std.mem.indexOf(u8, text, "\"phase\":\"ready\"") != null or
        std.mem.indexOf(u8, text, "\"phase\": \"ready\"") != null;

    if (!ready) {
        return false;
    }

    std.Io.Dir.cwd().access(arrival.io, arrival.database, .{}) catch return false;

    return true;
}

fn of(ctx: *Context) *Arrival {
    std.debug.assert(ctx.user_data != null);

    return @ptrCast(@alignCast(ctx.user_data.?));
}

/// The record as it stands, as a JSON object; an empty one before the first report.
fn load(arena: std.mem.Allocator, arrival: *const Arrival) !std.json.ObjectMap {
    std.debug.assert(arrival.record.len > 0);

    const limit: std.Io.Limit = .limited(record_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(arrival.io, arrival.record, arena, limit) catch {
        return .empty;
    };
    const Value = std.json.Value;
    // JSON at the edge: the move's record as kept in `.publr/arriving.json` on disk.
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return .empty;

    return if (value == .object) value.object else .empty;
}

/// The admin's own files: the page needs its styles and scripts. No plugin's: no plugin
/// runs before the site is here.
fn files(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(std.mem.startsWith(u8, request.path(), assets.prefix));

    if (std.mem.indexOf(u8, request.path(), "/plugin/") != null) {
        return response.text(.not_found, "Not found");
    }

    return assets.serve(request, response, ctx);
}

/// `GET /admin/arriving.json`: the move, without the arrival token's hash.
fn read(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var record = load(ctx.arena, of(ctx)) catch return error.OutOfMemory;

    _ = record.orderedRemove("token_hash");

    try response.set_header("Cache-Control", "no-store");
    try response.json(.ok, std.json.Value{
        .object = record,
    });
}

/// `POST /api/arriving`: a move from another machine reports where it is. The body is the
/// record; the arrival token, as Bearer, must be the one whose hash the file holds.
fn report(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    const arrival = of(ctx);
    const stored = load(ctx.arena, arrival) catch return error.OutOfMemory;
    const kept = text_of(stored, "token_hash") orelse "";
    const given = bearer(request) orelse "";

    if (kept.len != token_hash_len or given.len == 0 or !matches(given, kept)) {
        return response.json(.unauthorized, .{
            .@"error" = "BadCredentials",
        });
    }

    const Value = std.json.Value;
    // JSON at the edge: the record a move on another machine posts to `/api/arriving`.
    const body = std.json.parseFromSliceLeaky(Value, ctx.arena, request.body, .{}) catch {
        return response.json(.bad_request, .{
            .@"error" = "Invalid",
        });
    };

    if (body != .object or request.body.len > record_bytes_max) {
        return response.json(.bad_request, .{
            .@"error" = "Invalid",
        });
    }

    var record = body.object;

    try record.put(ctx.arena, "token_hash", .{
        .string = kept,
    });

    // JSON at the edge: the move's record written to `.publr/arriving.json` on disk.
    const text = std.json.Stringify.valueAlloc(ctx.arena, std.json.Value{
        .object = record,
    }, .{}) catch return error.OutOfMemory;

    std.Io.Dir.cwd().writeFile(arrival.io, .{
        .sub_path = arrival.record,
        .data = text,
    }) catch return response.json(.internal_server_error, .{
        .@"error" = "NotWritten",
    });

    try response.json(.ok, .{
        .reported = true,
    });
}

/// Every other page: the arrival page, with the site's name and direction as the record
/// has them so far.
fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.path().len > 0);

    const record = load(ctx.arena, of(ctx)) catch return error.OutOfMemory;
    const name = text_of(record, "name") orelse "";
    const direction = text_of(record, "direction") orelse "down";
    const shown = try admin.chrome.signed_out_at(ctx.arena, "/admin");

    try response.set_header("Cache-Control", "no-store");
    try admin.render.page(response, ctx.arena, shown, .ok, admin.views.Arriving, .{
        .name = if (name.len > 0) name else "the site",
        .direction = direction,
    });
}

fn text_of(record: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    std.debug.assert(key.len > 0);

    const value = record.get(key) orelse return null;

    return if (value == .string) value.string else null;
}

fn bearer(request: *Request) ?[]const u8 {
    std.debug.assert(request.method() == .post);

    const header = request.header("authorization") orelse return null;
    const prefix = "Bearer ";

    if (!std.ascii.startsWithIgnoreCase(header, prefix)) {
        return null;
    }

    return std.mem.trim(u8, header[prefix.len..], " ");
}

/// Whether `token` hashes to `hash_hex`, compared in constant time.
fn matches(token: []const u8, hash_hex: []const u8) bool {
    std.debug.assert(hash_hex.len == token_hash_len);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});

    const hex = std.fmt.bytesToHex(digest, .lower);
    var wanted: [token_hash_len]u8 = undefined;

    @memcpy(&wanted, hash_hex);

    return std.crypto.timing_safe.eql([token_hash_len]u8, hex, wanted);
}

/// The hash of an arrival token, as the record keeps it.
pub fn hash_of(token: []const u8) [token_hash_len]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});

    return std.fmt.bytesToHex(digest, .lower);
}

test "an arrival token matches its own hash and no other" {
    const hash = hash_of("a-token");

    try std.testing.expect(matches("a-token", &hash));
    try std.testing.expect(!matches("another", &hash));
}
