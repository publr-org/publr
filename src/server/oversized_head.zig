//! A request whose head is over the HTTP layer's limits because the browser sends more cookies
//! than fit: the cookies of other Publr sites the browser keeps for this host (a host that
//! served several sites, as `localhost` did on every port), which the site cannot otherwise
//! be rid of. In place of the 431, the answer expires every cookie of another Publr it can see
//! (`publr_…_<mark>`, a mark not this site's) and asks for the same address again, so the
//! next request fits. The site's own cookies stay: its session survives. A head with nothing
//! to expire still gets the 431: nothing else would change on the way back.

const std = @import("std");
const http = @import("../lib/http.zig");
const identity = @import("../adapters/rest/identity.zig");
const Project = @import("project.zig").Project;

/// Most cookies one answer expires; a head with more is answered again on the way back.
pub const names_max: u32 = 512;
/// Most paths each is expired under: the request path's leading segments.
pub const paths_max: u32 = 8;
const name_len_max: u32 = 256;
const target_len_max: u32 = 8 << 10;
/// The HTTP layer's head limit, for the tests.
const head_limit: u32 = 16 << 10;

/// The HTTP layer's `on_head_too_large`.
pub fn answer(head: []const u8, out: *std.Io.Writer, ctx: *http.Context) bool {
    std.debug.assert(head.len > 0);
    std.debug.assert(ctx.user_data != null);

    const project = Project.of(ctx);

    return write_answer(head, own_mark(project.session_cookie), out) catch false;
}

/// The mark on this site's cookie names (`publr_session_<mark>`); empty when they carry none.
fn own_mark(session_cookie: []const u8) []const u8 {
    std.debug.assert(session_cookie.len > 0);
    std.debug.assert(identity.cookie_mark_len > 0);

    return mark_of(session_cookie) orelse "";
}

/// The mark a Publr cookie name ends with (`_` and `cookie_mark_len` lowercase hex), or null
/// for a name that is not a Publr's or carries none.
fn mark_of(name: []const u8) ?[]const u8 {
    std.debug.assert(name.len <= name_len_max);

    const mark_len = identity.cookie_mark_len;

    if (!std.mem.startsWith(u8, name, "publr_") or name.len < "publr_".len + mark_len + 1) {
        return null;
    }

    const mark = name[name.len - mark_len ..];

    if (name[name.len - mark_len - 1] != '_') {
        return null;
    }

    for (mark) |char| {
        const hex = std.ascii.isDigit(char) or (char >= 'a' and char <= 'f');

        if (!hex) {
            return null;
        }
    }

    return mark;
}

/// The answer to `head`, written whole to `out`: false when it has no cookie of another
/// Publr to expire, or names no address to ask again.
pub fn write_answer(head: []const u8, own: []const u8, out: *std.Io.Writer) !bool {
    std.debug.assert(head.len > 0);
    std.debug.assert(own.len == 0 or own.len == identity.cookie_mark_len);

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return false;
    var words = std.mem.splitScalar(u8, head[0..line_end], ' ');
    _ = words.next() orelse return false;
    const target = words.next() orelse return false;

    if (target.len == 0 or target[0] != '/' or target.len > target_len_max) {
        return false;
    }

    if (std.mem.indexOfAny(u8, target, "\r\n") != null) {
        return false;
    }

    var names_buffer: [names_max][]const u8 = undefined;
    const names = foreign_names(head[line_end + 2 ..], own, &names_buffer);

    if (names.len == 0) {
        return false;
    }

    var paths_buffer: [paths_max][]const u8 = undefined;
    const paths = paths_of(target, &paths_buffer);
    const secure = if (forwarded_https(head[line_end + 2 ..])) "; Secure" else "";

    try out.writeAll("HTTP/1.1 307 Temporary Redirect\r\n");

    for (names) |name| {
        for (paths) |path| {
            try out.print("Set-Cookie: {s}=; Path={s}; Max-Age=0{s}\r\n", .{ name, path, secure });
        }
    }

    try out.print("Location: {s}\r\nCache-Control: no-store\r\nContent-Length: 0\r\n" ++
        "Connection: close\r\n\r\n", .{target});

    return true;
}

/// Every cookie name in the head's `Cookie` headers that is another Publr's, once each. A
/// head cut short may end mid-cookie: a name without its `=` is left out.
fn foreign_names(
    headers: []const u8,
    own: []const u8,
    buffer: *[names_max][]const u8,
) []const []const u8 {
    std.debug.assert(own.len <= identity.cookie_mark_len);
    std.debug.assert(buffer.len == names_max);

    var count: u32 = 0;
    var lines = std.mem.splitSequence(u8, headers, "\r\n");

    while (lines.next()) |line| {
        if (line.len == 0) {
            break;
        }

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;

        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "cookie")) {
            continue;
        }

        var pairs = std.mem.splitScalar(u8, line[colon + 1 ..], ';');

        while (pairs.next()) |pair| {
            if (count == names_max) {
                return buffer[0..count];
            }

            const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const name = std.mem.trim(u8, pair[0..equals], " \t");

            if (name.len == 0 or name.len > name_len_max) {
                continue;
            }

            const mark = mark_of(name) orelse continue;

            if (std.mem.eql(u8, mark, own) or seen(buffer[0..count], name)) {
                continue;
            }

            buffer[count] = name;
            count += 1;
        }
    }

    return buffer[0..count];
}

fn seen(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(names.len <= names_max);

    for (names) |known| {
        if (std.mem.eql(u8, known, name)) {
            return true;
        }
    }

    return false;
}

/// `/` and each leading run of the path's segments (`/branches`, `/branches/a`): every path a
/// cookie sent with this request can have been kept under.
fn paths_of(target: []const u8, buffer: *[paths_max][]const u8) []const []const u8 {
    std.debug.assert(target.len > 0 and target[0] == '/');
    std.debug.assert(buffer.len == paths_max);

    const path = target[0 .. std.mem.indexOfAny(u8, target, "?#") orelse target.len];
    var count: u32 = 1;

    buffer[0] = "/";

    var at: usize = 1;

    while (at < path.len and count < paths_max) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;

        if (end > at) {
            buffer[count] = path[0..end];
            count += 1;
        }

        at = end + 1;
    }

    return buffer[0..count];
}

/// The proxy in front says the browser asked over HTTPS, where cookies are kept `Secure`.
fn forwarded_https(headers: []const u8) bool {
    std.debug.assert(headers.len <= 1 << 20);

    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    var count: u32 = 0;

    while (lines.next()) |line| : (count += 1) {
        if (line.len == 0) {
            break;
        }

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");

        if (std.ascii.eqlIgnoreCase(name, "x-forwarded-proto")) {
            return std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[colon + 1 ..], " \t"), "https");
        }
    }

    std.debug.assert(count <= headers.len);

    return false;
}

fn stuffed_head(arena: std.mem.Allocator, own: []const u8, others: u32) ![]const u8 {
    std.debug.assert(own.len == identity.cookie_mark_len);
    std.debug.assert(others <= names_max);

    var cookies: std.Io.Writer.Allocating = .init(arena);

    try cookies.writer.print("publr_session_{s}=mine; theme=dark", .{own});

    for (0..others) |index| {
        try cookies.writer.print("; publr_visitor_{x:0>8}=0123456789abcdef0123456789abcdef", .{
            index,
        });
        try cookies.writer.print("; publr_session_{x:0>8}=0123456789abcdef0123456789abcdef", .{
            index,
        });
    }

    return std.fmt.allocPrint(arena, "GET /admin/build?x=1 HTTP/1.1\r\n" ++
        "Host: admin.shop.localhost\r\nCookie: {s}\r\n\r\n", .{cookies.written()});
}

test "a head stuffed with other sites' cookies is answered by expiring theirs, never ours" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const own = "a1b2c3d4";
    // Over the HTTP layer's head limit: what turned a local admin into a 431.
    const head = try stuffed_head(arena, own, 200);

    try std.testing.expect(head.len > head_limit);

    var buffer: [256 << 10]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try std.testing.expect(try write_answer(head, own, &out));

    const written = out.buffered();

    try std.testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 307 Temporary Redirect\r\n"));
    const location = "\r\nLocation: /admin/build?x=1\r\n";

    try std.testing.expect(std.mem.indexOf(u8, written, location) != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Set-Cookie: publr_session_00000000=; " ++
        "Path=/; Max-Age=0\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Set-Cookie: publr_visitor_000000c7=; " ++
        "Path=/admin/build; Max-Age=0\r\n") != null);
    // The site's own session, and cookies that are no Publr's, are left as they are.
    try std.testing.expect(std.mem.indexOf(u8, written, "publr_session_" ++ own) == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "theme") == null);
    try std.testing.expectEqual(@as(usize, 400 * 3), std.mem.count(u8, written, "Set-Cookie: "));
}

test "a head cut short expires what it shows; a head with nothing to expire stays a 431" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const own = "a1b2c3d4";
    const whole = try stuffed_head(arena, own, 300);
    // As the HTTP layer hands it over: its head buffer's worth, ending mid-cookie.
    const cut = whole[0 .. head_limit - 7];
    var buffer: [256 << 10]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try std.testing.expect(try write_answer(cut, own, &out));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "publr_session_" ++ own) == null);

    out = .fixed(&buffer);

    const plain = "GET / HTTP/1.1\r\nHost: shop.localhost\r\nCookie: publr_session_a1b2c3d4=x; " ++
        "big=yyyy; publr_signed_in=1\r\n\r\n";

    try std.testing.expect(!try write_answer(plain, own, &out));
    try std.testing.expect(!try write_answer("GET\r\n\r\n", own, &out));
}

test "the paths a cookie sent with a request can be kept under" {
    var buffer: [paths_max][]const u8 = undefined;
    const paths = paths_of("/branches/a/admin?x=/y", &buffer);

    try std.testing.expectEqual(@as(usize, 4), paths.len);
    try std.testing.expectEqualStrings("/", paths[0]);
    try std.testing.expectEqualStrings("/branches/a/admin", paths[3]);
    try std.testing.expectEqual(@as(usize, 1), paths_of("/", &buffer).len);
    try std.testing.expectEqualStrings("e5f6a7b8", mark_of("publr_visitor_e5f6a7b8").?);
    try std.testing.expect(mark_of("publr_signed_in") == null);
    try std.testing.expect(mark_of("other_session_e5f6a7b8") == null);
}
