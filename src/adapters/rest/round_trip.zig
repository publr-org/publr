//! The browser's side of an OAuth round trip, shared by sign-in providers (`/auth/<provider>`)
//! and connections (`/auth/<plugin>/<name>`): a state and a PKCE verifier kept in a short
//! cookie on `/auth`, the address the provider sends the browser back to, and what the cookie
//! held, read on the way back.
const std = @import("std");
const http = @import("../../lib/http.zig");
const ids = @import("../../lib/id.zig");
const environment = @import("../../lib/environment.zig");
const rest_auth = @import("auth.zig");
const identity_module = @import("identity.zig");
const sign_on_operations = @import("../../operations/sign_on.zig");

const Error = http.Error;
const Request = http.Request;
const base64 = std.base64.url_safe_no_pad;

pub const cookie_lifetime_s: u32 = 10 * 60;
pub const verifier_len: u32 = ids.len * 2;
pub const next_len_max: u32 = 1024;
pub const challenge_len: u32 = base64.Encoder.calcSize(32);
/// An origin to advertise as the return's instead of the request's own, for a machine the
/// providers cannot reach: something at that origin sends the browser on to this one.
pub const callback_origin_variable = "PUBLR_AUTH_CALLBACK_ORIGIN";
const host_len_max: u32 = 255;

/// A round trip begun: what goes to the provider, and the cookie that keeps the rest.
pub const Begun = struct {
    state: []const u8,
    verifier: []const u8,
    challenge: []const u8,
    cookie: []const u8,
};

/// A fresh state and verifier, kept with `next` in cookie `cookie_name` for ten minutes.
pub fn begin(
    arena: std.mem.Allocator,
    io: std.Io,
    request: *const Request,
    cookie_name: []const u8,
    next: []const u8,
) Error!Begun {
    std.debug.assert(cookie_name.len > 0);
    std.debug.assert(next.len > 0 and next.len <= next_len_max);

    const state_buffer = try arena.alloc(u8, ids.len);
    const verifier_buffer = try arena.alloc(u8, verifier_len);
    const challenge_buffer = try arena.alloc(u8, challenge_len);
    const state = ids.random(io, state_buffer[0..ids.len]);
    const verifier = fresh_verifier(io, verifier_buffer[0..verifier_len]);
    const template = "{s}={s}.{s}.{s}; Path=/auth; HttpOnly; SameSite=Lax; Max-Age={d}{s}";

    return .{
        .state = state,
        .verifier = verifier,
        .challenge = challenge_of(verifier, challenge_buffer[0..challenge_len]),
        .cookie = try std.fmt.allocPrint(arena, template, .{
            cookie_name,
            state,
            verifier,
            try encode(arena, next),
            cookie_lifetime_s,
            identity_module.secure_suffix(request),
        }),
    };
}

/// The header that forgets cookie `cookie_name`.
pub fn cleared(
    arena: std.mem.Allocator,
    request: *const Request,
    cookie_name: []const u8,
) Error![]const u8 {
    std.debug.assert(cookie_name.len > 0);
    std.debug.assert(cookie_lifetime_s > 0);

    const gone = "{s}=; Path=/auth; HttpOnly; SameSite=Lax; Max-Age=0{s}";

    return std.fmt.allocPrint(arena, gone, .{
        cookie_name,
        identity_module.secure_suffix(request),
    });
}

/// What the cookie kept between the two routes.
pub const Pending = struct {
    state: []const u8,
    verifier: []const u8,
    next: []const u8,
};

pub fn pending(
    request: *const Request,
    arena: std.mem.Allocator,
    cookie_name: []const u8,
) ?Pending {
    std.debug.assert(verifier_len == 48);
    std.debug.assert(ids.len == 24);

    const header = request.header("cookie") orelse return null;
    const value = identity_module.cookie_value(header, cookie_name) orelse return null;
    var parts = std.mem.splitScalar(u8, value, '.');
    const state = parts.next() orelse return null;
    const verifier = parts.next() orelse return null;
    const encoded = parts.next() orelse return null;

    if (state.len != ids.len or verifier.len != verifier_len or parts.next() != null) {
        return null;
    }

    const next = decode(arena, encoded) orelse return null;

    return .{
        .state = state,
        .verifier = verifier,
        .next = if (rest_auth.local_path(next)) next else "/",
    };
}

/// `<scheme>://<host><path>`, as the provider must send the browser back: the request's own
/// origin, unless `PUBLR_AUTH_CALLBACK_ORIGIN` names another.
pub fn return_url(
    arena: std.mem.Allocator,
    request: *const Request,
    path: []const u8,
) Error![]const u8 {
    std.debug.assert(path.len > 0 and path[0] == '/');

    const advertised = environment.get(callback_origin_variable);

    return return_url_at(arena, advertised, request, path);
}

pub fn return_url_at(
    arena: std.mem.Allocator,
    advertised: ?[]const u8,
    request: *const Request,
    path: []const u8,
) Error![]const u8 {
    std.debug.assert(path.len > 0 and path[0] == '/');
    std.debug.assert(advertised == null or advertised.?.len > 0);

    if (advertised) |origin| {
        if (sign_on_operations.valid_issuer(origin)) {
            return std.fmt.allocPrint(arena, "{s}{s}", .{ origin, path });
        }
    }

    const proto = request.header("x-forwarded-proto") orelse "";
    const scheme: []const u8 = if (std.ascii.eqlIgnoreCase(proto, "https")) "https" else "http";
    const host = request.header("host") orelse "localhost";

    if (host.len == 0 or host.len > host_len_max) {
        return error.OutOfMemory;
    }

    for (host) |char| {
        const allowed = std.ascii.isAlphanumeric(char) or char == '.' or char == '-' or
            char == ':' or char == '[' or char == ']';

        if (!allowed) {
            return error.OutOfMemory;
        }
    }

    return std.fmt.allocPrint(arena, "{s}://{s}{s}", .{ scheme, host, path });
}

/// 48 hex characters of randomness: within PKCE's 43 to 128.
pub fn fresh_verifier(io: std.Io, out: *[verifier_len]u8) []const u8 {
    comptime std.debug.assert(verifier_len == 2 * ids.len);
    comptime std.debug.assert(verifier_len >= 43 and verifier_len <= 128);

    _ = ids.random(io, out[0..ids.len]);
    _ = ids.random(io, out[ids.len..]);

    return out;
}

/// `base64url(sha256(verifier))`, the `S256` challenge.
pub fn challenge_of(verifier: []const u8, out: *[challenge_len]u8) []const u8 {
    std.debug.assert(verifier.len == verifier_len);
    std.debug.assert(out.len == 43);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});

    return base64.Encoder.encode(out, &digest);
}

fn encode(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    std.debug.assert(text.len <= next_len_max);

    const out = try arena.alloc(u8, base64.Encoder.calcSize(text.len));

    return base64.Encoder.encode(out, text);
}

fn decode(arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
    std.debug.assert(next_len_max > 0);

    if (text.len > base64.Encoder.calcSize(next_len_max)) {
        return null;
    }

    const len = base64.Decoder.calcSizeForSlice(text) catch return null;
    const out = arena.alloc(u8, len) catch return null;

    base64.Decoder.decode(out, text) catch return null;

    return out;
}
