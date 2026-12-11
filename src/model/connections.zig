//! A plugin's connection to an account elsewhere (OAuth 2): the owner approves at the
//! provider, core swaps the code it brings back for a token and keeps it as the plugin's own
//! secret, refreshed when it runs out. What a connection declares, the addresses and bodies
//! of the round trip, and how the provider's answer reads.

const std = @import("std");
const secrets = @import("secrets.zig");
const relay = @import("relay.zig");
const outside = @import("outside.zig");

pub const name_len_max: u32 = 32;
pub const url_len_max: u32 = 512;
pub const scopes_max: u32 = 16;
pub const params_len_max: u32 = 256;
/// Each status a connection is in.
pub const Status = enum { connecting, connected, failed };
/// A token is refreshed this long before the provider says it runs out.
pub const refresh_early_ms: i64 = 60 * 1000;
/// What the provider says goes into a failed connection's message, at most.
pub const message_len_max: u32 = 300;

/// What a plugin declares on the secret a connection fills: `publr.Connected(.{ ... })`.
pub const Connection = @import("../publr/model/connection.zig").Connection;

/// The declaration is well formed; the message names what is not.
pub fn problem(connection: Connection) ?[]const u8 {
    std.debug.assert(name_len_max > 0);
    std.debug.assert(url_len_max > 0);

    if (!valid_name(connection.name)) {
        return "a connection's `.name` is lower case letters, digits and underscores, " ++
            "at most 32, and never `callback`";
    }

    if (connection.relay.len > 0 and !relay.valid_relay(connection.relay)) {
        return "a connection's `.relay` is an https address with a path " ++
            "(https://connect.example.com/google), nothing after it";
    }

    const own = connection.authorize_url.len > 0 or connection.token_url.len > 0 or
        connection.client_id.len > 0 or connection.client_secret.len > 0;

    if (!own and connection.relay.len == 0) {
        return "a connection names a `.relay`, or the owner's own app: " ++
            "`.authorize_url`, `.token_url` and `.client_id`";
    }

    if (own) {
        if (own_problem(connection)) |found| {
            return found;
        }
    }

    return problem_of_rest(connection);
}

fn own_problem(connection: Connection) ?[]const u8 {
    std.debug.assert(connection.name.len > 0);
    std.debug.assert(url_len_max > 0);

    if (!https_url(connection.authorize_url) or !https_url(connection.token_url)) {
        return "a connection's `.authorize_url` and `.token_url` are https addresses " ++
            "(http only to localhost) without a fragment, at most 512 characters";
    }

    if (!secrets.valid_name(connection.client_id)) {
        return "a connection's `.client_id` names a declared secret";
    }

    if (connection.client_secret.len > 0 and !secrets.valid_name(connection.client_secret)) {
        return "a connection's `.client_secret` names a declared secret, or is empty";
    }

    return null;
}

/// How Connect goes: the owner's own app once its client id is set, else the relay.
pub const Way = enum { own, relay };

/// The way a connection connects now; null when neither can (no relay, client id unset).
pub fn way_of(connection: Connection, client_id_set: bool) ?Way {
    std.debug.assert(connection.name.len > 0);
    std.debug.assert(!client_id_set or connection.client_id.len > 0);

    if (connection.client_id.len > 0 and client_id_set) {
        return .own;
    }

    if (connection.relay.len > 0) {
        return .relay;
    }

    return null;
}

/// The hosts a connection's token requests go to that `http.fetch`'s `domains` leave out:
/// the relay's and the token address's must both be granted, as any request is.
pub fn unlisted_host(connection: Connection, domains: []const []const u8) ?[]const u8 {
    std.debug.assert(connection.name.len > 0);
    std.debug.assert(domains.len <= outside.domains_max);

    const urls = [_][]const u8{ connection.relay, connection.token_url };

    for (urls) |url| {
        if (url.len == 0) {
            continue;
        }

        const host = relay.host_of(url);
        const name = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];

        if (!outside.listed(domains, name)) {
            return name;
        }
    }

    return null;
}

fn problem_of_rest(connection: Connection) ?[]const u8 {
    std.debug.assert(connection.name.len > 0);
    std.debug.assert(scopes_max > 0);

    if (connection.scopes.len > scopes_max) {
        return "a connection asks for 16 scopes at most";
    }

    for (connection.scopes) |scope| {
        if (scope.len == 0 or scope.len > url_len_max or !plain_text(scope)) {
            return "a connection's scope is plain text without spaces";
        }
    }

    if (connection.params.len > params_len_max or !plain_text(connection.params)) {
        return "a connection's `.params` is `name=value&name=value`, at most 256";
    }

    if (connection.back.len > 0 and !std.mem.startsWith(u8, connection.back, "/admin/")) {
        return "a connection's `.back` is a path under /admin/";
    }

    return null;
}

/// `google`, `google_calendar`: lower case, digits, underscores; never `callback`, the sign-in
/// providers' return.
pub fn valid_name(name: []const u8) bool {
    std.debug.assert(name_len_max > 0);

    if (name.len == 0 or name.len > name_len_max or !std.ascii.isLower(name[0])) {
        return false;
    }

    if (std.mem.eql(u8, name, "callback")) {
        return false;
    }

    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') {
            return false;
        }
    }

    return true;
}

fn https_url(url: []const u8) bool {
    std.debug.assert(url_len_max > 0);
    std.debug.assert(url.len <= 64 << 10);

    // Plain http only to this machine, for a stand-in provider: refused in production as
    // any request there is.
    const local = std.mem.startsWith(u8, url, "http://localhost:") or
        std.mem.startsWith(u8, url, "http://127.0.0.1:");

    if (url.len > url_len_max or !(std.mem.startsWith(u8, url, "https://") or local)) {
        return false;
    }

    const uri = std.Uri.parse(url) catch return false;

    return uri.fragment == null and uri.host != null and plain_text(url);
}

fn plain_text(text: []const u8) bool {
    std.debug.assert(text.len <= 64 << 10);
    std.debug.assert(url_len_max > 0);

    for (text) |byte| {
        if (byte <= ' ' or byte >= 0x7f or byte == '"' or byte == '<' or byte == '>') {
            return false;
        }
    }

    return true;
}

/// What the start of a round trip fills into the authorize address.
pub const Authorize = struct {
    client_id: []const u8,
    return_url: []const u8,
    state: []const u8,
    code_challenge: []const u8,
};

/// The address the owner's browser opens at the provider.
pub fn authorize_url(
    arena: std.mem.Allocator,
    connection: Connection,
    asked: Authorize,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(asked.state.len > 0);
    std.debug.assert(asked.code_challenge.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const joiner: []const u8 = if (std.mem.indexOfScalar(u8, connection.authorize_url, '?')) |_|
        "&"
    else
        "?";

    writer.print("{s}{s}response_type=code", .{ connection.authorize_url, joiner }) catch {
        return error.OutOfMemory;
    };
    try pair(writer, "client_id", asked.client_id);
    try pair(writer, "redirect_uri", asked.return_url);
    try pair(writer, "state", asked.state);
    try pair(writer, "code_challenge", asked.code_challenge);
    try pair(writer, "code_challenge_method", "S256");

    if (connection.scopes.len > 0) {
        try pair(writer, "scope", try std.mem.join(arena, " ", connection.scopes));
    }

    if (connection.params.len > 0) {
        writer.print("&{s}", .{connection.params}) catch return error.OutOfMemory;
    }

    return out.written();
}

fn pair(writer: *std.Io.Writer, key: []const u8, value: []const u8) error{OutOfMemory}!void {
    std.debug.assert(key.len > 0);
    std.debug.assert(value.len <= 64 << 10);

    writer.print("&{s}=", .{key}) catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(writer, value, unreserved) catch return error.OutOfMemory;
}

fn unreserved(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '-' or char == '.' or char == '_' or
        char == '~';
}

/// The form swapping the code for a token. The client's id and secret are `{secret:NAME}`
/// markers, filled in as the request leaves.
pub fn code_body(
    arena: std.mem.Allocator,
    connection: Connection,
    code: []const u8,
    verifier: []const u8,
    return_url: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(code.len > 0);
    std.debug.assert(verifier.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    writer.writeAll("grant_type=authorization_code") catch return error.OutOfMemory;
    try pair(writer, "code", code);
    try pair(writer, "redirect_uri", return_url);
    try pair(writer, "code_verifier", verifier);
    try client(writer, connection);

    return out.written();
}

/// The form swapping a refresh token for a new token.
pub fn refresh_body(
    arena: std.mem.Allocator,
    connection: Connection,
    refresh_token: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(refresh_token.len > 0);
    std.debug.assert(connection.client_id.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    writer.writeAll("grant_type=refresh_token") catch return error.OutOfMemory;
    try pair(writer, "refresh_token", refresh_token);
    try client(writer, connection);

    return out.written();
}

fn client(writer: *std.Io.Writer, connection: Connection) error{OutOfMemory}!void {
    std.debug.assert(secrets.valid_name(connection.client_id));
    std.debug.assert(connection.token_url.len > 0);

    writer.print("&client_id={{secret:{s}}}", .{connection.client_id}) catch {
        return error.OutOfMemory;
    };

    if (connection.client_secret.len > 0) {
        writer.print("&client_secret={{secret:{s}}}", .{connection.client_secret}) catch {
            return error.OutOfMemory;
        };
    }
}

/// What a token answer says: a token, or why not in the provider's words.
pub const Answer = union(enum) {
    token: Token,
    refused: []const u8,
};

pub const Token = struct {
    access_token: []const u8,
    /// Empty when the provider gave none: the token then lasts until it is refused.
    refresh_token: []const u8 = "",
    /// Seconds it lasts; 0 when the provider does not say.
    expires_in: u64 = 0,
};

const Read = struct {
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    expires_in: u64 = 0,
    @"error": []const u8 = "",
    error_description: []const u8 = "",
};

/// The provider's answer to a token request, with its HTTP status.
pub fn answer_of(arena: std.mem.Allocator, status: u16, body: []const u8) Answer {
    std.debug.assert(status >= 100 and status < 600);
    std.debug.assert(message_len_max > 0);

    // JSON at the edge: the outside provider's answer to a token request.
    const read = std.json.parseFromSliceLeaky(Read, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .{
        .refused = refused_status(arena, status),
    };
    const fits = read.access_token.len > 0 and read.access_token.len <= secrets.value_len_max and
        read.refresh_token.len <= secrets.value_len_max;

    if (status >= 200 and status < 300 and fits) {
        return .{
            .token = .{
                .access_token = read.access_token,
                .refresh_token = read.refresh_token,
                .expires_in = read.expires_in,
            },
        };
    }

    const words = if (read.error_description.len > 0) read.error_description else read.@"error";

    if (words.len == 0) {
        return .{
            .refused = refused_status(arena, status),
        };
    }

    return .{
        .refused = words[0..@min(words.len, message_len_max)],
    };
}

fn refused_status(arena: std.mem.Allocator, status: u16) []const u8 {
    std.debug.assert(status >= 100);
    std.debug.assert(message_len_max > 0);

    return std.fmt.allocPrint(arena, "The provider answered {d} without a token", .{
        status,
    }) catch "The provider answered without a token";
}

/// When a token answered at `now_ms` runs out; 0 for never said.
pub fn expires_at(token: Token, now_ms: i64) i64 {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(token.access_token.len > 0);

    if (token.expires_in == 0) {
        return 0;
    }

    const lasting_ms: i64 = @intCast(@min(token.expires_in, 366 * 24 * 60 * 60) * 1000);

    return now_ms + lasting_ms;
}

/// Whether a token running out at `expires_at_ms` is refreshed before it is used now.
pub fn needs_refresh(expires_at_ms: i64, now_ms: i64) bool {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(expires_at_ms >= 0);

    return expires_at_ms != 0 and now_ms + refresh_early_ms >= expires_at_ms;
}

const google: Connection = .{
    .name = "google",
    .authorize_url = "https://accounts.google.com/o/oauth2/v2/auth",
    .token_url = "https://oauth2.googleapis.com/token",
    .scopes = &.{ "openid", "https://www.googleapis.com/auth/calendar.readonly" },
    .client_id = "GOOGLE_CLIENT_ID",
    .client_secret = "GOOGLE_CLIENT_SECRET",
    .params = "access_type=offline&prompt=consent",
};

test "a declaration is checked: its name, https addresses, secrets, scopes and back" {
    try std.testing.expect(problem(google) == null);

    var shouting = google;
    shouting.name = "Google";
    try std.testing.expect(problem(shouting) != null);

    var callback = google;
    callback.name = "callback";
    try std.testing.expect(problem(callback) != null);

    var plain_http = google;
    plain_http.token_url = "http://oauth2.googleapis.com/token";
    try std.testing.expect(problem(plain_http) != null);

    var lower_secret = google;
    lower_secret.client_id = "google_client_id";
    try std.testing.expect(problem(lower_secret) != null);

    var spaced = google;
    spaced.scopes = &.{"read write"};
    try std.testing.expect(problem(spaced) != null);

    var elsewhere = google;
    elsewhere.back = "https://evil.example/";
    try std.testing.expect(problem(elsewhere) != null);

    var public_client = google;
    public_client.client_secret = "";
    try std.testing.expect(problem(public_client) == null);
}

test "the authorize address carries the client, return, state, challenge and scopes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try authorize_url(arena, google, .{
        .client_id = "123.apps",
        .return_url = "https://shop.example/auth/booking/google/back",
        .state = "abc",
        .code_challenge = "xyz",
    });

    try std.testing.expectEqualStrings("https://accounts.google.com/o/oauth2/v2/auth" ++
        "?response_type=code&client_id=123.apps" ++
        "&redirect_uri=https%3A%2F%2Fshop.example%2Fauth%2Fbooking%2Fgoogle%2Fback" ++
        "&state=abc&code_challenge=xyz&code_challenge_method=S256" ++
        "&scope=openid%20https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcalendar.readonly" ++
        "&access_type=offline&prompt=consent", url);
}

test "token requests name the client's secrets as markers, never values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const swap = try code_body(arena, google, "4/a b", "verifier", "https://s.example/back");

    try std.testing.expectEqualStrings("grant_type=authorization_code&code=4%2Fa%20b" ++
        "&redirect_uri=https%3A%2F%2Fs.example%2Fback&code_verifier=verifier" ++
        "&client_id={secret:GOOGLE_CLIENT_ID}&client_secret={secret:GOOGLE_CLIENT_SECRET}", swap);

    var public_client = google;
    public_client.client_secret = "";
    const refresh = try refresh_body(arena, public_client, "1//r");

    try std.testing.expectEqualStrings("grant_type=refresh_token&refresh_token=1%2F%2Fr" ++
        "&client_id={secret:GOOGLE_CLIENT_ID}", refresh);
}

test "an answer reads as a token, or as the provider's reason" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const given = answer_of(arena, 200, "{\"access_token\":\"ya29\",\"expires_in\":3599," ++
        "\"refresh_token\":\"1//r\",\"token_type\":\"Bearer\"}");
    try std.testing.expectEqualStrings("ya29", given.token.access_token);
    try std.testing.expectEqualStrings("1//r", given.token.refresh_token);
    try std.testing.expectEqual(@as(i64, 1000 + 3599 * 1000), expires_at(given.token, 1000));

    const refused = answer_of(arena, 400, "{\"error\":\"invalid_grant\"," ++
        "\"error_description\":\"Bad Request\"}");
    try std.testing.expectEqualStrings("Bad Request", refused.refused);

    const bare = answer_of(arena, 400, "{\"error\":\"invalid_client\"}");
    try std.testing.expectEqualStrings("invalid_client", bare.refused);

    const html = answer_of(arena, 502, "<html>");
    try std.testing.expect(std.mem.indexOf(u8, html.refused, "502") != null);

    const empty = answer_of(arena, 200, "{\"access_token\":\"\"}");
    try std.testing.expect(empty == .refused);
}

test "a token is refreshed a minute before it runs out, never when no end was said" {
    try std.testing.expect(!needs_refresh(0, 5_000_000));
    try std.testing.expect(!needs_refresh(10_000_000, 1_000_000));
    try std.testing.expect(needs_refresh(1_050_000, 1_000_000));
    try std.testing.expect(needs_refresh(900_000, 1_000_000));
}

/// What is wrong with a plugin's declared secrets as connections go: each connection checked,
/// named once, its client id and secret declared beside it as plain secrets. Checked as the
/// plugin builds and again as an installed one loads.
pub fn declared_problem(declared: []const secrets.Declared) ?[]const u8 {
    std.debug.assert(declared.len <= secrets.declared_max);
    std.debug.assert(name_len_max > 0);

    for (declared, 0..) |secret, index| {
        const connection = secret.connection orelse continue;

        if (problem(connection)) |found| {
            return found;
        }

        if (connection.client_id.len > 0 and !plain_secret(declared, connection.client_id)) {
            return "a connection's `.client_id` names a publr.Secret declared beside it";
        }

        if (connection.client_secret.len > 0 and
            !plain_secret(declared, connection.client_secret))
        {
            return "a connection's `.client_secret` names a publr.Secret declared beside it";
        }

        for (declared[index + 1 ..]) |later| {
            const other = later.connection orelse continue;

            if (std.mem.eql(u8, other.name, connection.name)) {
                return "two connections share a `.name`";
            }
        }
    }

    return null;
}

fn plain_secret(declared: []const secrets.Declared, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(declared.len <= secrets.declared_max);

    const found = secrets.declared_find(declared, name) orelse return false;

    return found.connection == null;
}

/// The connection named `name` among a plugin's declared secrets, with the secret it fills.
pub fn find(declared: []const secrets.Declared, name: []const u8) ?*const secrets.Declared {
    std.debug.assert(declared.len <= secrets.declared_max);
    std.debug.assert(name.len > 0);

    for (declared) |*secret| {
        const connection = secret.connection orelse continue;

        if (std.mem.eql(u8, connection.name, name)) {
            return secret;
        }
    }

    return null;
}

test "declared connections name their client secrets beside them, each name once" {
    const plain: secrets.Declared = .{
        .name = "GOOGLE_CLIENT_ID",
        .label = "Client id",
    };
    const hidden: secrets.Declared = .{
        .name = "GOOGLE_CLIENT_SECRET",
        .label = "Client secret",
    };
    const token: secrets.Declared = .{
        .name = "GOOGLE_TOKEN",
        .label = "Google Calendar",
        .connection = google,
    };

    try std.testing.expect(declared_problem(&.{ plain, hidden, token }) == null);
    try std.testing.expect(declared_problem(&.{ plain, token }) != null);
    try std.testing.expect(declared_problem(&.{ plain, hidden, token, token }) != null);
    try std.testing.expectEqualStrings("GOOGLE_TOKEN", find(&.{ plain, token }, "google").?.name);
    try std.testing.expect(find(&.{plain}, "google") == null);

    var self_client = token;
    self_client.connection.?.client_id = "GOOGLE_TOKEN";
    try std.testing.expect(declared_problem(&.{ hidden, self_client }) != null);
}

test "a connection names a relay, the owner's own app, or both; each checked" {
    const relayed: Connection = .{
        .name = "google",
        .relay = "https://connect.publr.app/google",
        .scopes = &.{"https://www.googleapis.com/auth/calendar.readonly"},
    };

    try std.testing.expect(problem(relayed) == null);
    try std.testing.expectEqual(Way.relay, way_of(relayed, false).?);

    var both = google;
    both.relay = relayed.relay;
    try std.testing.expect(problem(both) == null);
    try std.testing.expectEqual(Way.own, way_of(both, true).?);
    try std.testing.expectEqual(Way.relay, way_of(both, false).?);
    try std.testing.expect(way_of(google, false) == null);

    var neither = relayed;
    neither.relay = "";
    try std.testing.expect(problem(neither) != null);

    var half = relayed;
    half.client_id = "GOOGLE_CLIENT_ID";
    try std.testing.expect(problem(half) != null);

    var plain = relayed;
    plain.relay = "http://connect.publr.app/google";
    try std.testing.expect(problem(plain) != null);
}

test "a connection's token hosts are among http.fetch's domains" {
    var both = google;
    both.relay = "https://connect.publr.app/google";

    try std.testing.expect(unlisted_host(both, &.{ "connect.publr.app", "*.googleapis.com" }) ==
        null);
    try std.testing.expectEqualStrings("connect.publr.app", unlisted_host(both, &.{
        "*.googleapis.com",
    }).?);
    try std.testing.expectEqualStrings("oauth2.googleapis.com", unlisted_host(both, &.{
        "connect.publr.app",
    }).?);

    var local = both;
    local.relay = "http://localhost:47614/standin";
    local.token_url = "http://localhost:47613/token";
    try std.testing.expect(unlisted_host(local, &.{"localhost"}) == null);
}
