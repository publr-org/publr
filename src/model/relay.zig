//! A relay: a service a plugin's author runs for one provider, holding the author's OAuth
//! app, so an owner connects without registering an app of their own (`publr relay`). What
//! a site and a relay say to each other: the addresses, the start, the token forms, and the
//! checks both sides make. The site keeps the PKCE verifier and sends only its challenge.

const std = @import("std");

pub const start_path = "/start";
pub const back_path = "/back";
pub const token_path = "/token";
pub const url_len_max: u32 = 512;
pub const state_len_max: u32 = 128;
/// A PKCE challenge, `base64url(sha256(verifier))`: 43 characters.
pub const challenge_len: u32 = 43;
pub const verifier_len_min: u32 = 43;
pub const verifier_len_max: u32 = 128;
pub const code_len_max: u32 = 2048;
pub const token_len_max: u32 = 8 << 10;
pub const scope_len_max: u32 = 2048;
/// A form the relay reads, at most: a refresh token and its keys.
pub const form_len_max: u32 = 12 << 10;

/// `https://connect.publr.app/google`: https (http only to this machine), a host, a path of
/// lower case segments, nothing after it.
pub fn valid_relay(url: []const u8) bool {
    std.debug.assert(url_len_max > 0);
    std.debug.assert(url.len <= 64 << 10);

    const rest = after_origin(url) orelse return false;

    if (rest.len < 2 or rest[rest.len - 1] == '/') {
        return false;
    }

    for (rest) |char| {
        const allowed = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '/' or
            char == '_' or char == '-';

        if (!allowed) {
            return false;
        }
    }

    return std.mem.indexOf(u8, rest, "//") == null;
}

/// Where the relay sends the browser back: `<origin>/auth/<plugin>/<name>/back` exactly, so
/// it returns to nothing but a Publr site's connect address.
pub fn valid_return(url: []const u8) bool {
    std.debug.assert(url_len_max > 0);
    std.debug.assert(url.len <= 64 << 10);

    const rest = after_origin(url) orelse return false;
    var parts = std.mem.splitScalar(u8, rest, '/');
    const empty = parts.next() orelse return false;
    const auth = parts.next() orelse return false;
    const plugin = parts.next() orelse return false;
    const name = parts.next() orelse return false;
    const back = parts.next() orelse return false;

    if (empty.len != 0 or !std.mem.eql(u8, auth, "auth") or !std.mem.eql(u8, back, "back")) {
        return false;
    }

    return parts.next() == null and segment(plugin) and segment(name);
}

/// `shop.example` of `https://shop.example/auth/...`: the host and port of a URL either
/// check above passed.
pub fn host_of(url: []const u8) []const u8 {
    std.debug.assert(url.len <= url_len_max);

    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return "";
    const rest = url[scheme_end + 3 ..];
    const path_at = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;

    std.debug.assert(path_at <= rest.len);

    return rest[0..path_at];
}

/// The path after `scheme://host[:port]` of an https URL, or an http one to this machine;
/// null when it carries anything else (credentials, a query, a fragment, odd characters).
fn after_origin(url: []const u8) ?[]const u8 {
    std.debug.assert(url_len_max > 0);
    std.debug.assert(url.len <= 64 << 10);

    if (url.len > url_len_max) {
        return null;
    }

    const secure = std.mem.startsWith(u8, url, "https://");
    const plain = std.mem.startsWith(u8, url, "http://");

    if (!secure and !plain) {
        return null;
    }

    const host = host_of(url);

    if (host.len == 0 or !host_text(host) or (plain and !this_machine(host))) {
        return null;
    }

    const scheme_len: u32 = if (secure) "https://".len else "http://".len;
    const rest = url[scheme_len + host.len ..];

    if (rest.len == 0 or rest[0] != '/') {
        return null;
    }

    return rest;
}

fn host_text(host: []const u8) bool {
    std.debug.assert(host.len <= url_len_max);

    if (host[0] == '.' or host[0] == '-' or host[0] == ':') {
        return false;
    }

    for (host) |char| {
        const allowed = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '.' or
            char == '-' or char == ':';

        if (!allowed) {
            return false;
        }
    }

    return true;
}

/// `localhost`, `127.0.0.1` or a `*.localhost` name, with a port or without.
pub fn this_machine(host: []const u8) bool {
    std.debug.assert(host.len <= url_len_max);

    const name = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];

    return std.mem.eql(u8, name, "localhost") or std.mem.eql(u8, name, "127.0.0.1") or
        std.mem.endsWith(u8, name, ".localhost");
}

fn segment(text: []const u8) bool {
    std.debug.assert(text.len <= url_len_max);

    if (text.len == 0 or text.len > 64 or !std.ascii.isLower(text[0])) {
        return false;
    }

    for (text) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return false;
        }
    }

    return true;
}

/// What a site sends a relay to start: where to come back, its own state, the challenge,
/// and the scopes, space separated.
pub const Start = struct {
    return_url: []const u8,
    state: []const u8,
    code_challenge: []const u8,
    scope: []const u8 = "",
};

/// What is wrong with a start, as the relay reads it.
pub fn start_problem(start: Start) ?[]const u8 {
    std.debug.assert(state_len_max > 0);
    std.debug.assert(challenge_len > 0);

    if (!valid_return(start.return_url)) {
        return "The return address is not a Publr site's connect address";
    }

    if (start.state.len == 0 or start.state.len > state_len_max or !token_text(start.state)) {
        return "The state is missing or malformed";
    }

    const challenge_fits = start.code_challenge.len == challenge_len and
        token_text(start.code_challenge);

    if (!challenge_fits) {
        return "The code challenge is missing or malformed";
    }

    if (start.scope.len > scope_len_max or !scope_text(start.scope)) {
        return "The scopes are malformed";
    }

    return null;
}

/// Letters, digits, `-` and `_`: base64url, hex and ids alike.
pub fn token_text(text: []const u8) bool {
    std.debug.assert(text.len <= 64 << 10);
    std.debug.assert(state_len_max > 0);

    for (text) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_') {
            return false;
        }
    }

    return true;
}

/// `token_text`, dots too: a client id.
pub fn token_text_dotted(text: []const u8) bool {
    std.debug.assert(text.len <= 64 << 10);
    std.debug.assert(state_len_max > 0);

    for (text) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_' and char != '.') {
            return false;
        }
    }

    return true;
}

fn scope_text(text: []const u8) bool {
    std.debug.assert(text.len <= 64 << 10);
    std.debug.assert(scope_len_max > 0);

    for (text) |char| {
        if (char < ' ' or char >= 0x7f or char == '"' or char == '<' or char == '>') {
            return false;
        }
    }

    return true;
}

/// The address the site sends the owner's browser to: the relay's start, asked.
pub fn start_url(arena: std.mem.Allocator, relay: []const u8, start: Start) ![]const u8 {
    std.debug.assert(valid_relay(relay));
    std.debug.assert(start_problem(start) == null);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    try writer.print("{s}{s}?", .{ relay, start_path });
    try pair(writer, "return", start.return_url, true);
    try pair(writer, "state", start.state, false);
    try pair(writer, "code_challenge", start.code_challenge, false);
    try pair(writer, "scope", start.scope, false);

    return out.written();
}

/// `&key=value` (or `key=value` first), the value percent-encoded.
pub fn pair(writer: *std.Io.Writer, key: []const u8, value: []const u8, first: bool) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(value.len <= 64 << 10);

    try writer.print("{s}{s}=", .{ if (first) "" else "&", key });
    try std.Uri.Component.percentEncode(writer, value, unreserved);
}

fn unreserved(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '-' or char == '.' or char == '_' or
        char == '~';
}

/// The site's swap, sent to the relay: the code and the verifier only it holds.
pub fn code_form(arena: std.mem.Allocator, code: []const u8, verifier: []const u8) ![]const u8 {
    std.debug.assert(code.len > 0 and code.len <= code_len_max);
    std.debug.assert(verifier.len >= verifier_len_min and verifier.len <= verifier_len_max);

    var out: std.Io.Writer.Allocating = .init(arena);

    try pair(&out.writer, "grant_type", "authorization_code", true);
    try pair(&out.writer, "code", code, false);
    try pair(&out.writer, "code_verifier", verifier, false);

    return out.written();
}

/// The site's refresh, sent to the relay.
pub fn refresh_form(arena: std.mem.Allocator, refresh_token: []const u8) ![]const u8 {
    std.debug.assert(refresh_token.len > 0);
    std.debug.assert(refresh_token.len <= token_len_max);

    var out: std.Io.Writer.Allocating = .init(arena);

    try pair(&out.writer, "grant_type", "refresh_token", true);
    try pair(&out.writer, "refresh_token", refresh_token, false);

    return out.written();
}

/// What a site asks the relay's token address for.
pub const Grant = union(enum) {
    code: struct {
        code: []const u8,
        verifier: []const u8,
    },
    refresh: []const u8,
};

/// A token form as the relay reads it: exactly the keys of one grant, each once, bounded;
/// null for anything else.
pub fn grant_of(arena: std.mem.Allocator, form: []const u8) !?Grant {
    std.debug.assert(form_len_max > 0);
    std.debug.assert(form.len <= 64 << 10);

    if (form.len > form_len_max) {
        return null;
    }

    const grant_type = try value_once(arena, form, "grant_type") orelse return null;

    if (std.mem.eql(u8, grant_type, "authorization_code")) {
        const code = try value_once(arena, form, "code") orelse return null;
        const verifier = try value_once(arena, form, "code_verifier") orelse return null;
        const fits = code.len > 0 and code.len <= code_len_max and
            verifier.len >= verifier_len_min and verifier.len <= verifier_len_max;

        if (!fits or keys_in(form) != 3) {
            return null;
        }

        return .{
            .code = .{
                .code = code,
                .verifier = verifier,
            },
        };
    }

    if (std.mem.eql(u8, grant_type, "refresh_token")) {
        const token = try value_once(arena, form, "refresh_token") orelse return null;

        if (token.len == 0 or token.len > token_len_max or keys_in(form) != 2) {
            return null;
        }

        return .{
            .refresh = token,
        };
    }

    return null;
}

fn keys_in(form: []const u8) u32 {
    std.debug.assert(form.len <= form_len_max);

    var count: u32 = 0;
    var parts = std.mem.splitScalar(u8, form, '&');

    while (parts.next()) |_| {
        count += 1;
    }

    std.debug.assert(count > 0);

    return count;
}

/// The value of `name` in a form or query, decoded; null when missing, sent twice, or not
/// decodable.
pub fn value_once(arena: std.mem.Allocator, form: []const u8, name: []const u8) !?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(form.len <= 64 << 10);

    var found: ?[]const u8 = null;
    var parts = std.mem.splitScalar(u8, form, '&');

    while (parts.next()) |part| {
        const equals = std.mem.indexOfScalar(u8, part, '=') orelse part.len;

        if (!std.mem.eql(u8, part[0..equals], name)) {
            continue;
        }

        if (found != null) {
            return null;
        }

        found = if (equals == part.len) "" else part[equals + 1 ..];
    }

    const raw = found orelse return null;
    const copy = try arena.dupe(u8, raw);

    for (copy) |*char| {
        if (char.* == '+') {
            char.* = ' ';
        }
    }

    for (copy, 0..) |char, index| {
        const whole = char != '%' or (index + 2 < copy.len and
            std.ascii.isHex(copy[index + 1]) and std.ascii.isHex(copy[index + 2]));

        if (!whole) {
            return null;
        }
    }

    return std.Uri.percentDecodeInPlace(copy);
}

test "a relay is an https address with a path, nothing after it" {
    try std.testing.expect(valid_relay("https://connect.publr.app/google"));
    try std.testing.expect(valid_relay("https://relay.example.com:8443/a/google_calendar"));
    try std.testing.expect(valid_relay("http://localhost:47614/standin"));
    try std.testing.expect(!valid_relay("http://connect.publr.app/google"));
    try std.testing.expect(!valid_relay("https://connect.publr.app"));
    try std.testing.expect(!valid_relay("https://connect.publr.app/"));
    try std.testing.expect(!valid_relay("https://connect.publr.app/google/"));
    try std.testing.expect(!valid_relay("https://connect.publr.app/google?x=1"));
    try std.testing.expect(!valid_relay("https://connect.publr.app/google#x"));
    try std.testing.expect(!valid_relay("https://user@connect.publr.app/google"));
    try std.testing.expect(!valid_relay("https://Connect.publr.app/google"));
    try std.testing.expect(!valid_relay("https://connect.publr.app//google"));
}

test "a relay returns only to a Publr site's connect address" {
    try std.testing.expect(valid_return("https://shop.example/auth/booking/google/back"));
    try std.testing.expect(valid_return("https://shop--admin.publr.app/auth/a_b/c1/back"));
    try std.testing.expect(valid_return("http://admin.localhost:18790/auth/calendar/x/back"));
    try std.testing.expect(!valid_return("http://shop.example/auth/booking/google/back"));
    try std.testing.expect(!valid_return("https://shop.example/auth/booking/google/back/"));
    try std.testing.expect(!valid_return("https://shop.example/auth/booking/google/back?a"));
    try std.testing.expect(!valid_return("https://shop.example/auth/booking/back"));
    try std.testing.expect(!valid_return("https://shop.example/login/booking/google/back"));
    try std.testing.expect(!valid_return("https://evil@shop.example/auth/b/g/back"));
    try std.testing.expect(!valid_return("https://shop.example/auth/../g/back"));
    try std.testing.expect(!valid_return("https://shop.example/auth/Booking/g/back"));
    try std.testing.expect(!valid_return("javascript://shop.example/auth/b/g/back"));
    try std.testing.expectEqualStrings(
        "admin.localhost:18790",
        host_of("http://admin.localhost:18790/auth/c/x/back"),
    );
}

test "a start is checked, and the site's address to the relay carries it encoded" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start: Start = .{
        .return_url = "https://shop.example/auth/booking/google/back",
        .state = "abc123",
        .code_challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
        .scope = "openid email",
    };

    try std.testing.expect(start_problem(start) == null);
    try std.testing.expectEqualStrings("https://connect.publr.app/google/start" ++
        "?return=https%3A%2F%2Fshop.example%2Fauth%2Fbooking%2Fgoogle%2Fback" ++
        "&state=abc123&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" ++
        "&scope=openid%20email", try start_url(arena, "https://connect.publr.app/google", start));

    var short = start;
    short.code_challenge = "abc";
    try std.testing.expect(start_problem(short) != null);

    var odd_state = start;
    odd_state.state = "a b";
    try std.testing.expect(start_problem(odd_state) != null);

    var tag = start;
    tag.scope = "<script>";
    try std.testing.expect(start_problem(tag) != null);
}

test "a token form reads as one grant exactly, or not at all" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verifier = "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv";

    const swap = (try grant_of(arena, try code_form(arena, "4/a b", verifier))).?;
    try std.testing.expectEqualStrings("4/a b", swap.code.code);
    try std.testing.expectEqualStrings(verifier, swap.code.verifier);

    const renew = (try grant_of(arena, try refresh_form(arena, "1//r"))).?;
    try std.testing.expectEqualStrings("1//r", renew.refresh);

    try std.testing.expect(try grant_of(arena, "grant_type=client_credentials") == null);
    try std.testing.expect(try grant_of(arena, "grant_type=refresh_token&refresh_token=a" ++
        "&client_secret=x") == null);
    try std.testing.expect(try grant_of(arena, "grant_type=refresh_token&refresh_token=a" ++
        "&refresh_token=b") == null);
    try std.testing.expect(try grant_of(arena, "grant_type=authorization_code&code=c" ++
        "&code_verifier=short") == null);
    try std.testing.expect(try grant_of(arena, "grant_type=refresh_token&refresh_token=%zz") ==
        null);
}

test {
    _ = @import("relay/provider.zig");
    _ = @import("relay/sealed.zig");
    _ = @import("relay/page.zig");
}
