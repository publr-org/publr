//! Request hooks: plugins seeing a page request before it is drawn
//! (`publr.hook.request(run)` in `.hooks`). A hook reads the path, headers, cookies and the
//! address's query; it may choose the value of one of its own dimensions the page is read in
//! (an A/B test's variation) and set cookies under its own name. It never decides whether
//! the page opens or where the visitor goes: that is a path gate or a redirect
//! (`.request.gates`, `.request.redirects`), asked for by path and failing closed. It reads
//! only, never calls out: a page waits on it. Pages stay static: what a hook chooses is only
//! how they are read.

const std = @import("std");
const model_dimension = @import("model/dimension.zig");

pub const cookies_max: u32 = 8;
/// Browsers keep a cookie at most 400 days.
pub const cookie_seconds_max: u32 = 400 * 24 * 60 * 60;
pub const cookie_value_max: u32 = 256;

/// A dimension's value one plugin chose for the page.
pub const Choice = struct {
    plugin: []const u8,
    dimension: []const u8,
    code: []const u8,
};

/// A cookie a plugin keeps on the visitor: `Path=/`, `SameSite=Lax`, `HttpOnly`, `Secure`
/// over HTTPS, for `seconds`.
pub const Cookie = struct {
    plugin: []const u8,
    name: []const u8,
    value: []const u8,
    seconds: u32,
};

/// The value of the cookie `name` in a `Cookie` header as sent; null when it is not there.
pub fn cookie_in(sent: []const u8, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    var parts = std.mem.splitScalar(u8, sent, ';');

    while (parts.next()) |part| {
        const pair = std.mem.trim(u8, part, " ");
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

        if (std.mem.eql(u8, pair[0..equals], name)) {
            return pair[equals + 1 ..];
        }
    }

    return null;
}

/// Whether `name` is the plugin's own: its name, or its name and `_` before more
/// (`ab_test`, `ab_test_hero`).
pub fn owned_by(plugin: []const u8, name: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    if (!std.mem.startsWith(u8, name, plugin)) {
        return false;
    }

    return name.len == plugin.len or name[plugin.len] == '_';
}

pub const PageRequest = struct {
    path_text: []const u8,
    /// The address's query, after `?`.
    query_text: []const u8 = "",
    /// Reads a request header by name, case-insensitively.
    header_of: *const fn (source: *const anyopaque, name: []const u8) ?[]const u8,
    source: *const anyopaque,
    /// The plugin whose hook runs now: what it chooses and sets is kept as its own.
    plugin: []const u8 = "",
    chosen: [model_dimension.dimensions_max]Choice = undefined,
    chosen_len: u32 = 0,
    cookies: [cookies_max]Cookie = undefined,
    cookies_len: u32 = 0,

    /// The path asked for, under the language's address taken off: `/about`.
    pub fn path(request: *const PageRequest) []const u8 {
        std.debug.assert(request.path_text.len > 0);

        return request.path_text;
    }

    pub fn header(request: *const PageRequest, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);

        return request.header_of(request.source, name);
    }

    /// A cookie the visitor sent, by name.
    pub fn cookie(request: *const PageRequest, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);

        const sent = request.header("cookie") orelse return null;

        return cookie_in(sent, name);
    }

    /// A value of the address's query as sent, not decoded: `?variation=b` gives `b`.
    pub fn query(request: *const PageRequest, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);

        var parts = std.mem.splitScalar(u8, request.query_text, '&');

        while (parts.next()) |part| {
            const equals = std.mem.indexOfScalar(u8, part, '=') orelse continue;

            if (std.mem.eql(u8, part[0..equals], name)) {
                return part[equals + 1 ..];
            }
        }

        return null;
    }

    /// Reads the page in `dimension` at `code` (empty: its main value). Only a dimension the
    /// plugin declares counts; the core checks the code against the dimension's values. A
    /// dimension chosen twice keeps the later code.
    pub fn choose(request: *PageRequest, dimension: []const u8, code: []const u8) void {
        std.debug.assert(dimension.len > 0);
        std.debug.assert(request.chosen_len <= model_dimension.dimensions_max);

        for (request.chosen[0..request.chosen_len]) |*choice| {
            const same = std.mem.eql(u8, choice.plugin, request.plugin) and
                std.mem.eql(u8, choice.dimension, dimension);

            if (same) {
                choice.code = code;

                return;
            }
        }

        if (request.chosen_len == model_dimension.dimensions_max) {
            return;
        }

        request.chosen[request.chosen_len] = .{
            .plugin = request.plugin,
            .dimension = dimension,
            .code = code,
        };
        request.chosen_len += 1;
    }

    /// Keeps a cookie on the visitor for `seconds` (at most 400 days), whatever the page
    /// answers: one that keeps a visitor's variation. Its name is the plugin's own (its
    /// name, or its name and `_` before more); its value is plain cookie text, at most 256
    /// bytes. Anything else, or a ninth cookie, is `Invalid`.
    pub fn set_cookie(
        request: *PageRequest,
        name: []const u8,
        value: []const u8,
        seconds: u32,
    ) error{Invalid}!void {
        std.debug.assert(request.plugin.len > 0);
        std.debug.assert(request.cookies_len <= cookies_max);

        const fits = owned_by(request.plugin, name) and cookie_text(name, false) and
            value.len <= cookie_value_max and cookie_text(value, true) and
            seconds <= cookie_seconds_max;

        if (!fits or request.cookies_len == cookies_max) {
            return error.Invalid;
        }

        request.cookies[request.cookies_len] = .{
            .plugin = request.plugin,
            .name = name,
            .value = value,
            .seconds = seconds,
        };
        request.cookies_len += 1;
    }

    pub fn chosen_list(request: *const PageRequest) []const Choice {
        std.debug.assert(request.chosen_len <= model_dimension.dimensions_max);

        return request.chosen[0..request.chosen_len];
    }

    pub fn cookie_list(request: *const PageRequest) []const Cookie {
        std.debug.assert(request.cookies_len <= cookies_max);

        return request.cookies[0..request.cookies_len];
    }

    /// Takes back what the hook running now chose and set, from the counts it started at:
    /// a hook that fails leaves nothing behind.
    pub fn undo_to(request: *PageRequest, chosen_len: u32, cookies_len: u32) void {
        std.debug.assert(chosen_len <= request.chosen_len);
        std.debug.assert(cookies_len <= request.cookies_len);

        request.chosen_len = chosen_len;
        request.cookies_len = cookies_len;
    }
};

/// A request header as an installed plugin's hook is given it.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// A page request as the host hands it to an installed plugin's hook: the path, the query,
/// and the headers it may read. Never `Authorization`, and of `Cookie` only the plugin's
/// own cookies: what signs a visitor in stays with the host.
pub const Asked = struct {
    path: []const u8,
    query: []const u8 = "",
    headers: []const Header = &.{},

    /// `PageRequest.header_of` over an `Asked`.
    pub fn header_of(source: *const anyopaque, name: []const u8) ?[]const u8 {
        const asked: *const Asked = @ptrCast(@alignCast(source));

        std.debug.assert(name.len > 0);

        for (asked.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) {
                return header.value;
            }
        }

        return null;
    }
};

/// A dimension's value as an installed plugin's hook chose it.
pub const Chose = struct {
    dimension: []const u8,
    code: []const u8,
};

/// A cookie as an installed plugin's hook set it.
pub const Kept = struct {
    name: []const u8,
    value: []const u8,
    seconds: u32,
};

/// What an installed plugin's hook hands back: what it chose and set. The host checks both
/// again as it takes them: the plugin's own dimensions and cookies only.
pub const Said = struct {
    chosen: []const Chose = &.{},
    cookies: []const Kept = &.{},
};

/// What a hook running in the sandbox chose and set, to hand back.
pub fn said_of(arena: std.mem.Allocator, request: *const PageRequest) error{OutOfMemory}!Said {
    const chosen = try arena.alloc(Chose, request.chosen_len);
    const cookies = try arena.alloc(Kept, request.cookies_len);

    std.debug.assert(request.chosen_len <= model_dimension.dimensions_max);

    for (request.chosen_list(), chosen) |choice, *out| {
        out.* = .{
            .dimension = choice.dimension,
            .code = choice.code,
        };
    }

    for (request.cookie_list(), cookies) |cookie, *out| {
        out.* = .{
            .name = cookie.name,
            .value = cookie.value,
            .seconds = cookie.seconds,
        };
    }

    return .{
        .chosen = chosen,
        .cookies = cookies,
    };
}

/// Takes what an installed plugin's hook said into `request`, as its plugin: each choice and
/// cookie checked as if the hook had made it here. A cookie that does not pass is `Invalid`.
pub fn take_said(request: *PageRequest, said: Said) error{Invalid}!void {
    std.debug.assert(request.plugin.len > 0);

    for (said.chosen) |choice| {
        if (choice.dimension.len == 0) {
            return error.Invalid;
        }

        request.choose(choice.dimension, choice.code);
    }

    for (said.cookies) |cookie| {
        try request.set_cookie(cookie.name, cookie.value, cookie.seconds);
    }
}

/// Cookie text: a name of letters, digits, `_` and `-`; a value of the bytes a cookie value
/// takes as it is (no space, quote, comma, semicolon or backslash).
fn cookie_text(text: []const u8, value: bool) bool {
    std.debug.assert(text.len < std.math.maxInt(u32));

    if (!value and text.len == 0) {
        return false;
    }

    for (text) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        const valued = byte > 0x20 and byte < 0x7f and byte != '"' and byte != ',' and
            byte != ';' and byte != '\\';

        if (!(if (value) valued else plain)) {
            return false;
        }
    }

    return true;
}

fn headers_of(_: *const anyopaque, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    return if (std.ascii.eqlIgnoreCase(name, "cookie")) "a=1; ab_test_hero=b" else null;
}

const testing_source: u8 = 0;

test "a request hook's request: cookies and the query read, a dimension chosen" {
    var request: PageRequest = .{
        .path_text = "/about",
        .header_of = headers_of,
        .source = &testing_source,
        .query_text = "x=1&variation=c",
        .plugin = "ab_test",
    };

    try std.testing.expectEqualStrings("b", request.cookie("ab_test_hero").?);
    try std.testing.expect(request.cookie("none") == null);
    try std.testing.expectEqualStrings("c", request.query("variation").?);

    request.choose("ab_test-hero", "a");
    request.choose("ab_test-hero", "b");

    try std.testing.expectEqual(@as(usize, 1), request.chosen_list().len);
    try std.testing.expectEqualStrings("b", request.chosen_list()[0].code);
    try std.testing.expectEqualStrings("ab_test", request.chosen_list()[0].plugin);
}

test "a hook sets only cookies of its own name, with plain values" {
    var request: PageRequest = .{
        .path_text = "/",
        .header_of = headers_of,
        .source = &testing_source,
        .plugin = "ab_test",
    };

    try request.set_cookie("ab_test_hero", "b", 60);
    try request.set_cookie("ab_test", "kept", 60);
    try std.testing.expectError(error.Invalid, request.set_cookie("session", "x", 60));
    try std.testing.expectError(error.Invalid, request.set_cookie("ab_testing", "x", 60));
    try std.testing.expectError(error.Invalid, request.set_cookie("ab_test_a", "x; Domain=.a", 60));
    try std.testing.expectError(error.Invalid, request.set_cookie("ab_test_a", "x", 500 << 20));
    try std.testing.expectEqual(@as(usize, 2), request.cookie_list().len);
}
