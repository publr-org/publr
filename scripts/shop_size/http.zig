//! Pages asked of a site's server as a browser asks them: straight to its port on this
//! computer, with the `Host` the browser would send (`admin.<site>.localhost`), and the
//! session cookie a one-time sign-in link gave. Redirects are not followed: the walk sees them.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// An admin page, sprite and inlined values included, with room.
const body_bytes_max: u32 = 32 << 20;

pub const Page = struct {
    status: u16,
    body: []const u8,
    location: []const u8 = "",
    milliseconds: u64,
};

pub const Browser = struct {
    io: std.Io,
    arena: Allocator,
    client: std.http.Client,
    /// The cookies the sign-in set (`publr_session=...`), as a `Cookie` header.
    cookie: []const u8 = "",

    pub fn init(io: std.Io, arena: Allocator) Browser {
        std.debug.assert(body_bytes_max > 0);
        std.debug.assert(body_bytes_max >= 1 << 20);

        return .{
            .io = io,
            .arena = arena,
            .client = .{
                .allocator = arena,
                .io = io,
            },
        };
    }

    /// `path` on the server at `port`, as asked for at `host`.
    pub fn get(browser: *Browser, port: u16, host: []const u8, path: []const u8) !Page {
        std.debug.assert(port > 0);
        std.debug.assert(path.len > 0 and path[0] == '/');

        const url = try std.fmt.allocPrint(browser.arena, "http://127.0.0.1:{d}{s}", .{
            port,
            path,
        });
        const started = std.Io.Timestamp.now(browser.io, .awake);
        const cookie: []const std.http.Header = if (browser.cookie.len > 0) &.{.{
            .name = "cookie",
            .value = browser.cookie,
        }} else &.{};
        var request = try browser.client.request(.GET, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .host = .{
                    .override = host,
                },
                .accept_encoding = .omit,
            },
            .extra_headers = cookie,
        });
        defer request.deinit();

        try request.sendBodiless();

        var response = try request.receiveHead(&.{});
        const location = try browser.arena.dupe(u8, response.head.location orelse "");

        try browser.keep_cookie(response.head);

        const status = @backingInt(response.head.status);
        const body = response.reader(&.{}).allocRemaining(
            browser.arena,
            .limited(body_bytes_max),
        ) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr().?,
            else => |other| return other,
        };
        const took = started.durationTo(std.Io.Timestamp.now(browser.io, .awake));

        return .{
            .status = status,
            .body = body,
            .location = location,
            .milliseconds = @intCast(@max(0, took.toMilliseconds())),
        };
    }

    fn keep_cookie(browser: *Browser, head: std.http.Client.Response.Head) !void {
        std.debug.assert(head.bytes.len > 0);
        std.debug.assert(browser.cookie.len < 4096);

        var headers = head.iterateHeaders();

        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "set-cookie")) {
                continue;
            }

            const pair = header.value[0 .. std.mem.indexOfScalar(u8, header.value, ';') orelse
                header.value.len];

            const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

            // A cookie cleared (`name=`) is not sent again; the rest, a branch's own
            // (`publr_session_<branch>`) included, are.
            if (equals + 1 == pair.len) {
                continue;
            }

            browser.cookie = if (browser.cookie.len == 0)
                try browser.arena.dupe(u8, pair)
            else
                try std.fmt.allocPrint(browser.arena, "{s}; {s}", .{ browser.cookie, pair });
        }
    }
};

/// The parts of `http://<host>[:port]/<path>`: its host and its path (`/` when none).
pub const Address = struct {
    host: []const u8,
    path: []const u8,

    pub fn parse(url: []const u8) ?Address {
        std.debug.assert(url.len < 1 << 16);

        const rest = if (std.mem.startsWith(u8, url, "http://")) url[7..] else return null;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const authority = rest[0..slash];
        const host = authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse
            authority.len];

        std.debug.assert(host.len <= authority.len);

        return .{
            .host = host,
            .path = if (slash == rest.len) "/" else rest[slash..],
        };
    }
};

test "an address's host and path" {
    const admin = Address.parse("http://admin.shop.localhost/auth/sign-on?token=x").?;
    const bare = Address.parse("http://shop.localhost:8100").?;

    try std.testing.expectEqualStrings("admin.shop.localhost", admin.host);
    try std.testing.expectEqualStrings("/auth/sign-on?token=x", admin.path);
    try std.testing.expectEqualStrings("shop.localhost", bare.host);
    try std.testing.expectEqualStrings("/", bare.path);
    try std.testing.expect(Address.parse("https://x") == null);
}
