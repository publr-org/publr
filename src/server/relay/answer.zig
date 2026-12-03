//! What the relay answers, one connection at a time on each worker:
//! `GET <name>/start` the page naming the site, a cookie binding this browser;
//! `POST <name>/start` (Continue, the cookie matching) on to the provider;
//! `GET <name>/back` the provider's return, checked, on to the site;
//! `POST <name>/token` the site's swap or refresh, the app's client added, the provider's
//! answer passed back. Nothing is kept; bodies, queries and cookies are never logged.

const std = @import("std");
const relay = @import("../../model/relay.zig");
const sealed = @import("../../model/relay/sealed.zig");
const page = @import("../../model/relay/page.zig");
const provider_model = @import("../../model/relay/provider.zig");
const secrets = @import("../../model/secrets.zig");
const request_data = @import("../../sdk/request_data.zig");
const timed = @import("../../operations/http_timed.zig");

const Provider = provider_model.Provider;
const cookie_name = "publr_relay";
const head_bytes: u32 = 16 << 10;
const answer_bytes_max: u32 = 64 << 10;
/// How long the provider may take to answer a token request.
const token_limit_ms: u32 = 15_000;

pub const Service = struct {
    io: std.Io,
    file: provider_model.File,
    key: secrets.Key,
    /// Each provider's client secret, in the file's order.
    client_secrets: []const []const u8,

    fn secure(service: *const Service) bool {
        return std.mem.startsWith(u8, service.file.origin, "https://");
    }

    fn secret_of(service: *const Service, provider: *const Provider) []const u8 {
        const index = provider - service.file.providers.ptr;

        std.debug.assert(index < service.client_secrets.len);

        return service.client_secrets[index];
    }
};

/// A worker: connections taken one after another, each answered and closed.
pub fn accept_all(service: *const Service, server: *std.Io.net.Server) void {
    std.debug.assert(service.file.providers.len > 0);

    while (true) {
        const stream = server.accept(service.io) catch |err| switch (err) {
            error.Canceled, error.SocketNotListening => return,
            else => continue,
        };

        serve_one(service, stream);
    }
}

pub fn serve_one(service: *const Service, stream: std.Io.net.Stream) void {
    std.debug.assert(head_bytes > 0);

    defer stream.close(service.io);

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();

    var in_buffer: [head_bytes]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var reader = stream.reader(service.io, &in_buffer);
    var writer = stream.writer(service.io, &out_buffer);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    const arena = arena_state.allocator();
    // Kept for the log: reading a body ends the head's text.
    const path = arena.dupe(u8, path_of(request.head.target)) catch return;
    const method = request.head.method;
    var exchange: Exchange = .{
        .service = service,
        .request = &request,
        .arena = arena,
    };
    const status = exchange.answer() catch |err| blk: {
        std.log.warn("relay: {s} failed: {t}", .{ path, err });
        break :blk 0;
    };

    std.log.info("relay: {t} {s} {d}", .{ method, path, status });
}

fn path_of(target: []const u8) []const u8 {
    std.debug.assert(target.len <= 64 << 10);

    return target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
}

const Route = enum { start, back, token };

const Exchange = struct {
    service: *const Service,
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,

    fn answer(exchange: *Exchange) !u16 {
        const target = exchange.request.head.target;
        const method = exchange.request.head.method;
        const path = path_of(target);
        const query = if (path.len < target.len) target[path.len + 1 ..] else "";

        std.debug.assert(target.len > 0);

        var parts = std.mem.splitScalar(u8, path, '/');
        _ = parts.next();
        const name = parts.next() orelse "";
        const step = parts.next() orelse "";
        const route = std.meta.stringToEnum(Route, step);
        const provider = provider_model.find(exchange.service.file, name);

        if (provider == null or route == null or parts.next() != null) {
            return exchange.plain(.not_found, "Not found");
        }

        return switch (route.?) {
            .start => if (method == .GET)
                exchange.ask(provider.?, query)
            else if (method == .POST)
                exchange.go(provider.?)
            else
                exchange.plain(.method_not_allowed, "Method not allowed"),
            .back => if (method == .GET)
                exchange.back(provider.?, query)
            else
                exchange.plain(.method_not_allowed, "Method not allowed"),
            .token => if (method == .POST)
                exchange.token(provider.?)
            else
                exchange.plain(.method_not_allowed, "Method not allowed"),
        };
    }

    /// The start as sent, in a query or a form; null when a value is missing or doubled.
    fn start_of(exchange: *Exchange, form: []const u8) !?relay.Start {
        std.debug.assert(form.len <= relay.form_len_max);
        std.debug.assert(exchange.request.head.target.len > 0);

        return .{
            .return_url = try relay.value_once(exchange.arena, form, "return") orelse return null,
            .state = try relay.value_once(exchange.arena, form, "state") orelse return null,
            .code_challenge = try relay.value_once(exchange.arena, form, "code_challenge") orelse
                return null,
            .scope = try relay.value_once(exchange.arena, form, "scope") orelse "",
        };
    }

    fn start_refused(start: ?relay.Start, provider: *const Provider) ?[]const u8 {
        const asked = start orelse return "The link is missing part of what it needs";

        std.debug.assert(provider.name.len > 0);

        if (relay.start_problem(asked)) |problem| {
            return problem;
        }

        if (!provider_model.scopes_allowed(provider.*, asked.scope)) {
            return "The plugin asks for access this relay does not offer";
        }

        return null;
    }

    /// `GET start`: the page naming the site, and the cookie binding this browser.
    fn ask(exchange: *Exchange, provider: *const Provider, query: []const u8) !u16 {
        std.debug.assert(provider.label.len > 0);
        std.debug.assert(query.len <= 64 << 10);

        if (query.len > relay.form_len_max) {
            return exchange.refuse("The link is too long");
        }

        const start = try exchange.start_of(query);

        if (start_refused(start, provider)) |reason| {
            return exchange.refuse(reason);
        }

        var nonce_buffer: [sealed.nonce_len]u8 = undefined;
        const nonce = sealed.fresh_nonce(exchange.service.io, &nonce_buffer);
        const html = try page.ask(exchange.arena, .{
            .label = provider.label,
            .site = relay.host_of(start.?.return_url),
            .start = start.?,
            .nonce = nonce,
            .cancel_url = try back_to_site(exchange.arena, start.?.return_url, .{
                .declined = start.?.state,
            }),
        });
        const binding = try std.fmt.allocPrint(exchange.arena, "{s}={s}; Path=/{s}/; " ++
            "Max-Age=600; HttpOnly; SameSite=Lax{s}", .{
            cookie_name,
            nonce,
            provider.name,
            if (exchange.service.secure()) "; Secure" else "",
        });

        return exchange.page_answer(.ok, html, provider, binding);
    }

    /// `POST start`: Continue, from this browser's page only (its cookie, which a form posted
    /// from another site never carries); on to the provider with the state sealed.
    fn go(exchange: *Exchange, provider: *const Provider) !u16 {
        std.debug.assert(provider.name.len > 0);
        std.debug.assert(relay.form_len_max > 0);

        // Headers first: reading the body ends them.
        const kept = try exchange.arena.dupe(u8, exchange.browser_nonce() orelse "");
        const form = try exchange.body() orelse return exchange.refuse("The form is too long");
        const start = try exchange.start_of(form);
        const nonce = try relay.value_once(exchange.arena, form, "nonce") orelse "";

        if (start_refused(start, provider)) |reason| {
            return exchange.refuse(reason);
        }

        if (!same_nonce(nonce, kept)) {
            return exchange.refuse("This page was not opened in this browser");
        }

        const service = exchange.service;
        const now_ms = now_of(service.io);
        const state = try sealed.seal(exchange.arena, service.io, service.key, provider.name, .{
            .return_url = start.?.return_url,
            .state = start.?.state,
            .nonce = kept,
            .expires_at_ms = now_ms + sealed.lasting_ms,
        });
        const url = try provider_model.authorize_url(
            exchange.arena,
            service.file.origin,
            provider.*,
            start.?.scope,
            state,
            start.?.code_challenge,
        );

        return exchange.redirect(url, null);
    }

    /// `GET back`: the provider's return, opened only in the browser that started it, in
    /// time; the code (or the refusal) sent on to the site with the site's own state.
    fn back(exchange: *Exchange, provider: *const Provider, query: []const u8) !u16 {
        std.debug.assert(provider.name.len > 0);
        std.debug.assert(query.len <= 64 << 10);

        if (query.len > relay.form_len_max) {
            return exchange.refuse("The return is too long");
        }

        const arena = exchange.arena;
        const state = try relay.value_once(arena, query, "state") orelse "";
        const service = exchange.service;
        const note = try sealed.open(
            arena,
            service.key,
            provider.name,
            state,
            exchange.browser_nonce() orelse "",
            now_of(service.io),
        ) orelse return exchange.refuse("This return was not started in this browser, " ++
            "or took longer than 10 minutes");
        const code = try relay.value_once(arena, query, "code") orelse "";
        const fits = code.len > 0 and code.len <= relay.code_len_max;
        const url = try back_to_site(arena, note.return_url, if (fits) .{
            .code = .{
                .code = code,
                .state = note.state,
            },
        } else .{
            .declined = note.state,
        });

        return exchange.redirect(url, try cleared(arena, provider, service.secure()));
    }

    /// `POST token`: the site's grant, exactly, with the app's client added; the provider's
    /// answer passed back as it came.
    fn token(exchange: *Exchange, provider: *const Provider) !u16 {
        std.debug.assert(provider.token_url.len > 0);
        std.debug.assert(answer_bytes_max > 0);

        const form = try exchange.body() orelse {
            return exchange.json(.bad_request, "{\"error\":\"invalid_request\"}");
        };
        const grant = try relay.grant_of(exchange.arena, form) orelse {
            return exchange.json(.bad_request, "{\"error\":\"invalid_request\"}");
        };
        const service = exchange.service;
        const asked = try provider_model.token_form(
            exchange.arena,
            service.file.origin,
            provider.*,
            grant,
            service.secret_of(provider),
        );
        const answered = timed.fetch(service.io, exchange.arena, .{
            .url = provider.token_url,
            .method = .POST,
            .payload = asked,
            .headers = &.{
                .{
                    .name = "content-type",
                    .value = "application/x-www-form-urlencoded",
                },
                .{
                    .name = "accept",
                    .value = "application/json",
                },
            },
            .body_max = answer_bytes_max,
        }, token_limit_ms) catch {
            return exchange.json(.bad_gateway, "{\"error\":\"temporarily_unavailable\"}");
        };

        return exchange.json(answered.status, answered.body);
    }

    fn body(exchange: *Exchange) !?[]const u8 {
        const length = exchange.request.head.content_length orelse 0;

        std.debug.assert(relay.form_len_max > 0);
        std.debug.assert(exchange.request.head.method == .POST);

        if (length > relay.form_len_max) {
            return null;
        }

        var buffer: [512]u8 = undefined;
        const reader = exchange.request.readerExpectNone(&buffer);

        return try reader.readAlloc(exchange.arena, @intCast(length));
    }

    fn browser_nonce(exchange: *Exchange) ?[]const u8 {
        std.debug.assert(cookie_name.len > 0);
        std.debug.assert(exchange.request.head.target.len > 0);

        var headers = exchange.request.iterateHeaders();

        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) {
                continue;
            }

            if (request_data.cookie_value(header.value, cookie_name)) |value| {
                return value;
            }
        }

        return null;
    }

    fn refuse(exchange: *Exchange, reason: []const u8) !u16 {
        std.debug.assert(reason.len > 0);
        std.debug.assert(reason.len <= 256);

        const html = try page.refused(exchange.arena, reason);

        return exchange.page_answer(.bad_request, html, null, null);
    }

    fn page_answer(
        exchange: *Exchange,
        status: std.http.Status,
        html: []const u8,
        provider: ?*const Provider,
        set_cookie: ?[]const u8,
    ) !u16 {
        std.debug.assert(html.len > 0);
        std.debug.assert(@backingInt(status) >= 200);

        // Continue posts here, then goes on to the provider: both allowed, nothing else.
        const form_to = if (provider) |each| origin_of(each.authorize_url) else "";
        const policy = try std.fmt.allocPrint(exchange.arena, "default-src 'none'; " ++
            "style-src 'unsafe-inline'; form-action 'self' {s}; frame-ancestors 'none'; " ++
            "base-uri 'none'", .{form_to});
        var headers: [7]std.http.Header = undefined;
        var count: u32 = 0;

        for (guarded) |header| {
            headers[count] = header;
            count += 1;
        }

        headers[count] = .{
            .name = "content-type",
            .value = "text/html; charset=utf-8",
        };
        count += 1;
        headers[count] = .{
            .name = "content-security-policy",
            .value = policy,
        };
        count += 1;

        if (set_cookie) |value| {
            headers[count] = .{
                .name = "set-cookie",
                .value = value,
            };
            count += 1;
        }

        try exchange.request.respond(html, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = headers[0..count],
        });

        return @backingInt(status);
    }

    fn redirect(exchange: *Exchange, url: []const u8, set_cookie: ?[]const u8) !u16 {
        std.debug.assert(url.len > 0);
        std.debug.assert(std.mem.indexOfAny(u8, url, "\r\n") == null);

        var headers: [6]std.http.Header = undefined;
        var count: u32 = 0;

        for (guarded) |header| {
            headers[count] = header;
            count += 1;
        }

        headers[count] = .{
            .name = "location",
            .value = url,
        };
        count += 1;

        if (set_cookie) |value| {
            headers[count] = .{
                .name = "set-cookie",
                .value = value,
            };
            count += 1;
        }

        try exchange.request.respond("", .{
            .status = .see_other,
            .keep_alive = false,
            .extra_headers = headers[0..count],
        });

        return 303;
    }

    fn json(exchange: *Exchange, status: std.http.Status, text: []const u8) !u16 {
        std.debug.assert(text.len <= answer_bytes_max);
        std.debug.assert(@backingInt(status) >= 100);

        var headers: [guarded.len + 1]std.http.Header = undefined;

        @memcpy(headers[0..guarded.len], &guarded);
        headers[guarded.len] = .{
            .name = "content-type",
            .value = "application/json",
        };

        try exchange.request.respond(text, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = &headers,
        });

        return @backingInt(status);
    }

    fn plain(exchange: *Exchange, status: std.http.Status, text: []const u8) !u16 {
        std.debug.assert(text.len > 0);
        std.debug.assert(@backingInt(status) >= 400);

        try exchange.request.respond(text, .{
            .status = status,
            .keep_alive = false,
            .extra_headers = &guarded,
        });

        return @backingInt(status);
    }
};

/// On every answer: never kept by a browser or a proxy, never naming where it came from.
const guarded = [_]std.http.Header{
    .{
        .name = "cache-control",
        .value = "no-store",
    },
    .{
        .name = "referrer-policy",
        .value = "no-referrer",
    },
    .{
        .name = "x-content-type-options",
        .value = "nosniff",
    },
    .{
        .name = "x-frame-options",
        .value = "DENY",
    },
};

fn same_nonce(sent: []const u8, kept: []const u8) bool {
    std.debug.assert(sealed.nonce_len > 0);
    std.debug.assert(sent.len <= 64 << 10);

    if (sent.len != sealed.nonce_len or kept.len != sealed.nonce_len) {
        return false;
    }

    return std.crypto.timing_safe.eql(
        [sealed.nonce_len]u8,
        sent[0..sealed.nonce_len].*,
        kept[0..sealed.nonce_len].*,
    );
}

fn now_of(io: std.Io) i64 {
    std.debug.assert(sealed.lasting_ms > 0);

    const now = std.Io.Clock.real.now(io);
    const now_ms: i64 = @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));

    std.debug.assert(now_ms > 0);

    return now_ms;
}

fn origin_of(url: []const u8) []const u8 {
    std.debug.assert(url.len <= relay.url_len_max);

    const host = relay.host_of(url);
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return "";

    return url[0 .. scheme_end + 3 + host.len];
}

fn cleared(arena: std.mem.Allocator, provider: *const Provider, secure: bool) ![]const u8 {
    std.debug.assert(provider.name.len > 0);
    std.debug.assert(cookie_name.len > 0);

    return std.fmt.allocPrint(arena, "{s}=; Path=/{s}/; Max-Age=0; HttpOnly; " ++
        "SameSite=Lax{s}", .{ cookie_name, provider.name, if (secure) "; Secure" else "" });
}

/// What goes back to the site: the code with its state, or a refusal with it.
const Back = union(enum) {
    code: struct {
        code: []const u8,
        state: []const u8,
    },
    declined: []const u8,
};

fn back_to_site(arena: std.mem.Allocator, return_url: []const u8, sent: Back) ![]const u8 {
    std.debug.assert(relay.valid_return(return_url));
    std.debug.assert(std.mem.indexOfScalar(u8, return_url, '?') == null);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    try writer.print("{s}?", .{return_url});

    switch (sent) {
        .code => |given| {
            try relay.pair(writer, "code", given.code, true);
            try relay.pair(writer, "state", given.state, false);
        },
        .declined => |state| {
            try relay.pair(writer, "error", "access_denied", true);
            try relay.pair(writer, "state", state, false);
        },
    }

    return out.written();
}

test "the site is sent the code and its own state, or a refusal, encoded" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const site = "https://shop.example/auth/booking/google/back";

    try std.testing.expectEqualStrings(site ++ "?code=4%2Fa%26b&state=s1", try back_to_site(
        arena,
        site,
        .{
            .code = .{
                .code = "4/a&b",
                .state = "s1",
            },
        },
    ));
    try std.testing.expectEqualStrings(site ++ "?error=access_denied&state=s1", try back_to_site(
        arena,
        site,
        .{
            .declined = "s1",
        },
    ));
    const one = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const other = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    try std.testing.expect(same_nonce(one, one));
    try std.testing.expect(!same_nonce(one, other));
    try std.testing.expect(!same_nonce("", ""));
    try std.testing.expectEqualStrings("https://accounts.google.com", origin_of(
        "https://accounts.google.com/o/oauth2/v2/auth",
    ));
}
