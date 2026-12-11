//! A sign-in provider as core keeps it, built-in or installed: its button and the plugin's
//! operations for each step, by full name (`magic_link.send`). Made from
//! `define(.sign_in_providers = …)` as Publr compiles, or read from an installed plugin's
//! manifest. Pure: the routes and operations decide what to do with it.
const std = @import("std");
const identity = @import("identity.zig");
const public = @import("../publr/sign_in.zig");

pub const providers_max: u32 = public.providers_max;
pub const label_len_max: u32 = 32;
pub const icon_len_max: u32 = 4096;
pub const header_len_max: u32 = 64;
pub const operation_len_max: u32 = 192;
/// How long the exchange may take, all its requests together: the visitor waits on it.
pub const exchange_ms_max: u32 = public.exchange_ms_max;
/// How long a link or code core made stays good.
pub const code_lifetime_ms: i64 = 15 * std.time.ms_per_min;
/// What the person types at the first step, at most.
pub const value_len_max: u32 = 254;

/// What the first step asks for: the page's input type and how core checks it.
pub const Field = @import("../publr/model/sign_in.zig").Field;

/// A first step that asks the person for something, then sends them a link or a code.
pub const Ask = struct {
    field: Field,
    /// The input's label: "Your email".
    label: []const u8,
    /// Delivers the link core made: `publr.sign_in.Send` in, `publr.sign_in.Sent` out.
    send: []const u8,
};

/// A step in the browser (passkeys): core runs the prompt with the options the plugin gives.
pub const Browser = struct {
    /// `publr.sign_in.Challenge` in, `publr.sign_in.Prompt` out.
    options: []const u8,
};

/// Who the person is, read from a header a proxy in front puts on every request.
pub const FromRequest = struct {
    header: []const u8,
    /// `publr.sign_in.Header` in, `publr.sign_in.Read` out.
    read: []const u8,
    /// `publr.sign_in.Claims` in, `publr.sign_in.Member` out; empty: nobody gets an account
    /// by arriving.
    organization_member: []const u8 = "",
};

pub const Declared = struct {
    /// In identity rows: `[a-z][a-z0-9_]*`, at most 96, under the plugin's name
    /// (`auth_github`).
    name: []const u8,
    /// Its part of `/auth/<path>` and `/auth/<path>/callback`, named for the service
    /// (`github`), as the service's console holds the callback; empty: the name. Two
    /// providers never share one.
    path: []const u8 = "",
    /// On its button: "GitHub", "Email me a link".
    label: []const u8,
    /// One path on a 24 by 24 canvas, filled with the button's text colour.
    icon: []const u8,
    /// The plugin that declares it.
    plugin: []const u8,
    /// `publr.sign_in.Offer` in, `publr.sign_in.Available` out; empty: available once the
    /// plugin's declared secrets are set.
    available: []const u8 = "",
    /// Where to send the browser: `publr.sign_in.Authorize` in, `publr.sign_in.Location`
    /// out. Its callback carries `state`, checked against the browser's cookie.
    authorize: []const u8 = "",
    ask: ?Ask = null,
    browser: ?Browser = null,
    /// Who the code that came back stands for: `publr.sign_in.Callback` in,
    /// `publr.sign_in.Claims` out. Empty only with `from_request`.
    exchange: []const u8 = "",
    from_request: ?FromRequest = null,
};

/// How someone starts signing in with it.
pub const Way = enum {
    /// Sent to the provider and back (`authorize`).
    redirect,
    /// Asked for an email or a number first (`ask`).
    ask,
    /// A prompt in the browser (`browser`).
    browser,
    /// A header the proxy in front sets.
    proxy,
    /// Only a link someone else made (Cloud's environments): no button.
    link,
};

pub fn way_of(declared: Declared) Way {
    std.debug.assert(declared.name.len > 0);

    if (declared.from_request != null) {
        return .proxy;
    }

    if (declared.authorize.len > 0) {
        return .redirect;
    }

    if (declared.ask != null) {
        return .ask;
    }

    if (declared.browser != null) {
        return .browser;
    }

    return .link;
}

/// What is wrong with the declaration, or null.
pub fn problem(declared: Declared) ?[]const u8 {
    comptime std.debug.assert(label_len_max > 0);

    if (!identity.valid_provider(declared.name)) {
        return "`name` is [a-z][a-z0-9_]*, at most 96 characters";
    }

    if (declared.path.len > 0 and !identity.valid_provider(declared.path)) {
        return "`path` is [a-z][a-z0-9_]*, at most 96 characters";
    }

    if (declared.label.len == 0 or declared.label.len > label_len_max) {
        return "`label` is 1 to 32 characters";
    }

    if (declared.icon.len == 0 or declared.icon.len > icon_len_max) {
        return "`icon` is a path of 1 to 4096 characters";
    }

    return steps_problem(declared);
}

fn steps_problem(declared: Declared) ?[]const u8 {
    std.debug.assert(declared.name.len > 0);

    var ways: u32 = 0;

    for ([_]bool{
        declared.authorize.len > 0,
        declared.ask != null,
        declared.browser != null,
        declared.from_request != null,
    }) |set| {
        ways += @intFromBool(set);
    }

    if (ways > 1) {
        return "a provider has one way in: `authorize`, `ask`, `browser` or `from_request`";
    }

    if (declared.from_request) |reading| {
        if (declared.exchange.len > 0) {
            return "a provider read from the request has no `exchange`";
        }

        if (!valid_header(reading.header)) {
            return "`from_request.header` is a lower-case header name, at most 64 characters";
        }

        return null;
    }

    if (declared.exchange.len == 0) {
        return "a provider needs `exchange`: who the code that came back stands for";
    }

    if (declared.ask) |asking| {
        if (asking.label.len == 0 or asking.label.len > label_len_max) {
            return "`ask.label` is 1 to 32 characters";
        }
    }

    return null;
}

fn valid_header(header: []const u8) bool {
    std.debug.assert(header_len_max > 0);

    if (header.len == 0 or header.len > header_len_max) {
        return false;
    }

    for (header) |char| {
        const allowed = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '-';

        if (!allowed) {
            return false;
        }
    }

    return true;
}

/// What the person typed, as the field takes it: an email with one `@` and a dot after it,
/// a phone number of digits (a leading `+`, spaces and dashes dropped), any text without
/// control characters. Null when it is not one.
pub fn value_of(
    field: Field,
    typed: []const u8,
    buffer: *[value_len_max]u8,
) ?[]const u8 {
    std.debug.assert(buffer.len == value_len_max);

    const trimmed = std.mem.trim(u8, typed, " \t\r\n");

    if (trimmed.len == 0 or trimmed.len > value_len_max) {
        return null;
    }

    for (trimmed) |char| {
        if (char < 0x20 or char == 0x7f) {
            return null;
        }
    }

    return switch (field) {
        .text => trimmed,
        .email => email_of(trimmed, buffer),
        .phone => phone_of(trimmed, buffer),
    };
}

fn email_of(typed: []const u8, buffer: *[value_len_max]u8) ?[]const u8 {
    std.debug.assert(typed.len > 0 and typed.len <= buffer.len);

    const at = std.mem.indexOfScalar(u8, typed, '@') orelse return null;
    const domain = typed[at + 1 ..];
    const one_at = std.mem.indexOfScalar(u8, domain, '@') == null;
    const dot = std.mem.indexOfScalar(u8, domain, '.');
    const has_dot = dot != null and dot.? > 0 and dot.? + 1 < domain.len;

    if (at == 0 or !one_at or !has_dot or std.mem.indexOfScalar(u8, typed, ' ') != null) {
        return null;
    }

    return std.ascii.lowerString(buffer[0..typed.len], typed);
}

fn phone_of(typed: []const u8, buffer: *[value_len_max]u8) ?[]const u8 {
    std.debug.assert(typed.len > 0 and typed.len <= buffer.len);

    var len: u32 = 0;

    for (typed, 0..) |char, index| {
        if (char == ' ' or char == '-') {
            continue;
        }

        if (!std.ascii.isDigit(char) and !(char == '+' and index == 0)) {
            return null;
        }

        buffer[len] = char;
        len += 1;
    }

    const digits = if (len > 0 and buffer[0] == '+') len - 1 else len;

    if (digits < 6 or digits > 15) {
        return null;
    }

    return buffer[0..len];
}

/// The provider read from the request, when one is declared: a site has one proxy.
pub fn proxy_of(list: []const Declared) ?*const Declared {
    std.debug.assert(list.len <= providers_max * 8);

    for (list) |*declared| {
        if (declared.from_request != null) {
            return declared;
        }
    }

    return null;
}

/// Its part of `/auth/<path>`: the path it declares, else its name.
pub fn path_of(declared: Declared) []const u8 {
    std.debug.assert(declared.name.len > 0);

    return if (declared.path.len > 0) declared.path else declared.name;
}

/// Whether the two would answer at one `/auth/<path>` or share a name.
pub fn clash(one: Declared, other: Declared) bool {
    std.debug.assert(one.name.len > 0);
    std.debug.assert(other.name.len > 0);

    return std.mem.eql(u8, one.name, other.name) or
        std.mem.eql(u8, path_of(one), path_of(other));
}

/// The provider at `/auth/<path>` in `list`, when one is declared.
pub fn find_path(list: []const Declared, path: []const u8) ?*const Declared {
    std.debug.assert(list.len <= providers_max * 8);

    for (list) |*declared| {
        if (std.mem.eql(u8, path_of(declared.*), path)) {
            return declared;
        }
    }

    return null;
}

/// The provider of that name in `list`, when one is declared.
pub fn find(list: []const Declared, name: []const u8) ?*const Declared {
    std.debug.assert(list.len <= providers_max * 8);

    for (list) |*declared| {
        if (std.mem.eql(u8, declared.name, name)) {
            return declared;
        }
    }

    return null;
}

const testing_provider: Declared = .{
    .name = "trusting",
    .label = "Trusting",
    .icon = "M2 2h20v20H2z",
    .plugin = "trust",
    .authorize = "trust.authorize",
    .exchange = "trust.exchange",
};

test "a provider has a name, a button and one way in" {
    try std.testing.expect(problem(testing_provider) == null);
    try std.testing.expectEqual(Way.redirect, way_of(testing_provider));

    var link = testing_provider;
    link.authorize = "";
    try std.testing.expect(problem(link) == null);
    try std.testing.expectEqual(Way.link, way_of(link));

    var asking = link;
    asking.ask = .{
        .field = .email,
        .label = "Your email",
        .send = "trust.send",
    };
    try std.testing.expectEqual(Way.ask, way_of(asking));

    var two = asking;
    two.authorize = "trust.authorize";
    try std.testing.expect(problem(two) != null);

    var no_exchange = testing_provider;
    no_exchange.exchange = "";
    try std.testing.expect(problem(no_exchange) != null);

    var bad_name = testing_provider;
    bad_name.name = "Bad Name";
    try std.testing.expect(problem(bad_name) != null);

    var proxy = link;
    proxy.exchange = "";
    proxy.from_request = .{
        .header = "X-Bad",
        .read = "trust.read",
    };
    try std.testing.expect(problem(proxy) != null);
    proxy.from_request.?.header = "x-good";
    try std.testing.expect(problem(proxy) == null);
    try std.testing.expectEqual(Way.proxy, way_of(proxy));
}

test "what the person typed is taken as the field asks" {
    var buffer: [value_len_max]u8 = undefined;

    const email = value_of(.email, " Ann@Example.com ", &buffer).?;
    try std.testing.expectEqualStrings("ann@example.com", email);
    try std.testing.expect(value_of(.email, "ann@example", &buffer) == null);
    try std.testing.expect(value_of(.email, "@example.com", &buffer) == null);
    try std.testing.expect(value_of(.email, "a@b@example.com", &buffer) == null);
    try std.testing.expect(value_of(.email, "", &buffer) == null);
    const phone = value_of(.phone, "+48 600-100-200", &buffer).?;
    try std.testing.expectEqualStrings("+48600100200", phone);
    try std.testing.expect(value_of(.phone, "12345", &buffer) == null);
    try std.testing.expect(value_of(.phone, "600 1oo 200", &buffer) == null);
    try std.testing.expectEqualStrings("ann", value_of(.text, "ann", &buffer).?);
    try std.testing.expect(value_of(.text, "a\x00b", &buffer) == null);
}

test "a provider answers at its path, else its name, and two never share one" {
    const named: Declared = .{
        .name = "auth_github",
        .path = "github",
        .label = "GitHub",
        .icon = "M0 0h24v24H0z",
        .plugin = "auth_github",
    };
    const plain: Declared = .{
        .name = "github",
        .label = "GitHub",
        .icon = "M0 0h24v24H0z",
        .plugin = "github",
    };
    const other: Declared = .{
        .name = "auth_google",
        .path = "google",
        .label = "Google",
        .icon = "M0 0h24v24H0z",
        .plugin = "auth_google",
    };
    const list = [_]Declared{ named, other };

    try std.testing.expectEqualStrings("github", path_of(named));
    try std.testing.expectEqualStrings("github", path_of(plain));
    try std.testing.expect(clash(named, plain));
    try std.testing.expect(!clash(named, other));
    try std.testing.expectEqualStrings("auth_google", find_path(&list, "google").?.name);
    try std.testing.expect(find_path(&list, "auth_github") == null);

    var bad = named;
    bad.path = "Git-Hub";
    try std.testing.expect(problem(bad) != null);
}
