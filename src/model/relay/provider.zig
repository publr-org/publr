//! A provider a relay serves, as its file names it: the author's OAuth app (its client id,
//! the variable holding its secret), the provider's addresses, and the scopes it may ask
//! for. The relay serves only these: never an address a site names.

const std = @import("std");
const relay = @import("../relay.zig");
const secrets = @import("../secrets.zig");

pub const providers_max: u32 = 32;
pub const name_len_max: u32 = 32;
pub const label_len_max: u32 = 64;
pub const client_id_len_max: u32 = 256;
pub const scopes_max: u32 = 32;

/// One provider in the relay's file.
pub const Provider = struct {
    /// The last part of its address at the relay: `google` in
    /// `https://connect.publr.app/google`.
    name: []const u8,
    /// Its name as the owner reads it on the relay's page: `Google`.
    label: []const u8,
    authorize_url: []const u8,
    token_url: []const u8,
    /// The author's OAuth app's client id.
    client_id: []const u8,
    /// The environment variable holding the app's client secret: never in the file.
    client_secret_variable: []const u8,
    /// Added to the authorize address: `access_type=offline&prompt=consent`.
    params: []const u8 = "",
    /// The scopes a site may ask for; empty for any the provider grants the app.
    scopes: []const []const u8 = &.{},
};

/// The relay's file.
pub const File = struct {
    /// Where the relay is reached: `https://connect.publr.app`. A provider's address is
    /// `<origin>/<name>`, its return `<origin>/<name>/back`.
    origin: []const u8,
    providers: []const Provider,
};

/// What is wrong with the file, if anything.
pub fn file_problem(file: File) ?[]const u8 {
    std.debug.assert(providers_max > 0);
    std.debug.assert(name_len_max > 0);

    if (file.providers.len == 0 or file.providers.len > providers_max) {
        return "the file names 1 to 32 providers";
    }

    for (file.providers, 0..) |provider, index| {
        if (provider_problem(file.origin, provider)) |found| {
            return found;
        }

        for (file.providers[index + 1 ..]) |later| {
            if (std.mem.eql(u8, later.name, provider.name)) {
                return "two providers share a name";
            }
        }
    }

    return null;
}

fn provider_problem(origin: []const u8, provider: Provider) ?[]const u8 {
    std.debug.assert(label_len_max > 0);
    std.debug.assert(origin.len <= 64 << 10);

    const address = address_buffer(origin, provider.name) orelse {
        return "`.origin` is https://host (http only to this machine), and each provider's " ++
            "`.name` lower case letters, digits and underscores";
    };

    if (!relay.valid_relay(address.slice())) {
        return "`.origin` is https://host (http only to this machine), nothing after it";
    }

    const label_fits = provider.label.len > 0 and provider.label.len <= label_len_max;
    const urls_fit = relay.valid_relay(path_free(provider.authorize_url)) and
        relay.valid_relay(path_free(provider.token_url));

    if (!label_fits or !urls_fit) {
        return "a provider has a `.label`, and https `.authorize_url` and `.token_url`";
    }

    const client_fits = provider.client_id.len > 0 and
        provider.client_id.len <= client_id_len_max and relay.token_text_dotted(provider.client_id);

    if (!client_fits or !secrets.valid_name(provider.client_secret_variable)) {
        return "a provider has a `.client_id`, and `.client_secret_variable` names an " ++
            "environment variable";
    }

    if (provider.scopes.len > scopes_max) {
        return "a provider lists 32 scopes at most";
    }

    return null;
}

/// A provider's address with any query left off, to check it as a relay address is.
fn path_free(url: []const u8) []const u8 {
    std.debug.assert(url.len <= 64 << 10);

    return url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
}

const Address = struct {
    buffer: [relay.url_len_max]u8 = undefined,
    len: u32 = 0,

    fn slice(address: *const Address) []const u8 {
        return address.buffer[0..address.len];
    }
};

fn address_buffer(origin: []const u8, name: []const u8) ?Address {
    std.debug.assert(name_len_max > 0);
    std.debug.assert(origin.len <= 64 << 10);

    if (name.len == 0 or name.len > name_len_max or !std.ascii.isLower(name[0])) {
        return null;
    }

    for (name) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return null;
        }
    }

    var address: Address = .{};
    const written = std.fmt.bufPrint(&address.buffer, "{s}/{s}", .{ origin, name }) catch {
        return null;
    };

    address.len = @intCast(written.len);

    return address;
}

/// The provider named `name` in the file.
pub fn find(file: File, name: []const u8) ?*const Provider {
    std.debug.assert(file.providers.len <= providers_max);
    std.debug.assert(name.len <= 64 << 10);

    for (file.providers) |*provider| {
        if (std.mem.eql(u8, provider.name, name)) {
            return provider;
        }
    }

    return null;
}

/// Whether every scope a site asks for is one the provider allows.
pub fn scopes_allowed(provider: Provider, scope: []const u8) bool {
    std.debug.assert(scope.len <= relay.scope_len_max);
    std.debug.assert(provider.scopes.len <= scopes_max);

    if (provider.scopes.len == 0) {
        return true;
    }

    var asked = std.mem.tokenizeScalar(u8, scope, ' ');

    while (asked.next()) |one| {
        var found = false;

        for (provider.scopes) |allowed| {
            found = found or std.mem.eql(u8, allowed, one);
        }

        if (!found) {
            return false;
        }
    }

    return true;
}

/// Where the provider sends the browser back: the relay's own `/back`.
pub fn return_url(arena: std.mem.Allocator, origin: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(origin.len > 0);
    std.debug.assert(name.len > 0);

    return std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ origin, name, relay.back_path });
}

/// The provider's authorize address: the author's client, the relay's return, the relay's
/// sealed state, and the site's challenge.
pub fn authorize_url(
    arena: std.mem.Allocator,
    origin: []const u8,
    provider: Provider,
    scope: []const u8,
    sealed_state: []const u8,
    code_challenge: []const u8,
) ![]const u8 {
    std.debug.assert(sealed_state.len > 0);
    std.debug.assert(code_challenge.len == relay.challenge_len);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const first = std.mem.indexOfScalar(u8, provider.authorize_url, '?') == null;

    try writer.print("{s}{s}", .{ provider.authorize_url, if (first) "?" else "&" });
    try relay.pair(writer, "response_type", "code", true);
    try relay.pair(writer, "client_id", provider.client_id, false);
    try relay.pair(writer, "redirect_uri", try return_url(arena, origin, provider.name), false);
    try relay.pair(writer, "state", sealed_state, false);
    try relay.pair(writer, "code_challenge", code_challenge, false);
    try relay.pair(writer, "code_challenge_method", "S256", false);

    if (scope.len > 0) {
        try relay.pair(writer, "scope", scope, false);
    }

    if (provider.params.len > 0) {
        try writer.print("&{s}", .{provider.params});
    }

    return out.written();
}

/// The form the relay sends the provider: the site's grant with the app's client added.
pub fn token_form(
    arena: std.mem.Allocator,
    origin: []const u8,
    provider: Provider,
    grant: relay.Grant,
    client_secret: []const u8,
) ![]const u8 {
    std.debug.assert(client_secret.len > 0);
    std.debug.assert(provider.client_id.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    switch (grant) {
        .code => |swap| {
            try relay.pair(writer, "grant_type", "authorization_code", true);
            try relay.pair(writer, "code", swap.code, false);
            try relay.pair(writer, "code_verifier", swap.verifier, false);
            try relay.pair(
                writer,
                "redirect_uri",
                try return_url(arena, origin, provider.name),
                false,
            );
        },
        .refresh => |token| {
            try relay.pair(writer, "grant_type", "refresh_token", true);
            try relay.pair(writer, "refresh_token", token, false);
        },
    }

    try relay.pair(writer, "client_id", provider.client_id, false);
    try relay.pair(writer, "client_secret", client_secret, false);

    return out.written();
}

const google: Provider = .{
    .name = "google",
    .label = "Google",
    .authorize_url = "https://accounts.google.com/o/oauth2/v2/auth",
    .token_url = "https://oauth2.googleapis.com/token",
    .client_id = "123-abc.apps.googleusercontent.com",
    .client_secret_variable = "PUBLR_RELAY_GOOGLE_SECRET",
    .params = "access_type=offline&prompt=consent",
    .scopes = &.{ "openid", "https://www.googleapis.com/auth/calendar.readonly" },
};

test "a relay's file is checked: its origin, each provider, names once" {
    const file: File = .{
        .origin = "https://connect.publr.app",
        .providers = &.{google},
    };

    try std.testing.expect(file_problem(file) == null);
    try std.testing.expectEqual(&file.providers[0], find(file, "google").?);
    try std.testing.expect(find(file, "github") == null);

    var trailing = file;
    trailing.origin = "https://connect.publr.app/";
    try std.testing.expect(file_problem(trailing) != null);

    var plain = file;
    plain.origin = "http://connect.publr.app";
    try std.testing.expect(file_problem(plain) != null);

    var twice = file;
    twice.providers = &.{ google, google };
    try std.testing.expect(file_problem(twice) != null);

    var secret_in_file = google;
    secret_in_file.client_secret_variable = "not a variable";
    twice.providers = &.{secret_in_file};
    try std.testing.expect(file_problem(twice) != null);
}

test "only the scopes the provider allows are asked for" {
    try std.testing.expect(scopes_allowed(google, "openid"));
    try std.testing.expect(scopes_allowed(google, ""));
    try std.testing.expect(!scopes_allowed(google, "openid https://mail.google.com/"));

    var any = google;
    any.scopes = &.{};
    try std.testing.expect(scopes_allowed(any, "https://mail.google.com/"));
}

test "the provider is asked with the relay's client and return, the site's challenge" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";

    const origin = "https://connect.publr.app";
    const url = try authorize_url(arena, origin, google, "openid", "s.t", challenge);

    try std.testing.expectEqualStrings("https://accounts.google.com/o/oauth2/v2/auth" ++
        "?response_type=code&client_id=123-abc.apps.googleusercontent.com" ++
        "&redirect_uri=https%3A%2F%2Fconnect.publr.app%2Fgoogle%2Fback&state=s.t" ++
        "&code_challenge=" ++ challenge ++ "&code_challenge_method=S256&scope=openid" ++
        "&access_type=offline&prompt=consent", url);

    const form = try token_form(arena, "https://connect.publr.app", google, .{
        .refresh = "1//r",
    }, "shh");

    try std.testing.expectEqualStrings("grant_type=refresh_token&refresh_token=1%2F%2Fr" ++
        "&client_id=123-abc.apps.googleusercontent.com&client_secret=shh", form);
}
