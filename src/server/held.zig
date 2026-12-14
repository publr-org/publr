//! What a held site answers (`lib/hold.zig`): each request goes through the latch, and while
//! the site is held none of them writes. A page, an island, the admin's lists and whatever else
//! only reads answers as ever, without what it would have noted on the side. A request that
//! needed a write is answered 503 with `Retry-After` and `Publr-Held`, so whoever sent it
//! (a host moving the site, a command) can send it again: nothing of it happened, as every
//! write of it was refused before it began.
const std = @import("std");
const http = @import("../lib/http.zig");
const db = @import("../lib/db.zig");
const hold = @import("../lib/hold.zig");
const links = @import("../adapters/rest/links.zig");
const oauth = @import("oauth.zig");
const operator = @import("operator.zig");
const Project = @import("project.zig").Project;

/// On the 503 of a held site, so it is told from a fault.
pub const header = "Publr-Held";
const words = "This site is being moved to a newer release. Nothing of this was saved. " ++
    "Try again in a moment.";
/// The same as every refusal a script reads (`docs/rest.md`).
const refusal = "{\"error\":\"Held\",\"message\":\"" ++ words ++ "\",\"problems\":[]}";

/// What `serve` runs around every request.
pub const around: http.App.Around = .{
    .begin = &begin,
    .end = &end,
};

fn begin(asked: http.App.Asked, response: *http.Response, ctx: *http.Context) bool {
    const project: *Project = @ptrCast(@alignCast(ctx.user_data.?));
    const latch = project.latch orelse return true;

    if (latch.enter(.request)) {
        return true;
    }

    const runtime = project.connection.runtime;

    std.debug.assert(!runtime.refusing);

    if (asked) |request| {
        if (refused_unread(request)) {
            answer(asked, response);
            return false;
        }
    }

    runtime.refusing = true;
    runtime.refused = 0;

    return true;
}

fn end(asked: http.App.Asked, response: *http.Response, ctx: *http.Context) void {
    const project: *Project = @ptrCast(@alignCast(ctx.user_data.?));
    const latch = project.latch orelse return;
    const runtime = project.connection.runtime;

    std.debug.assert(runtime.refusing == (latch.within == null));

    if (!runtime.refusing) {
        latch.leave();
        return;
    }

    runtime.refusing = false;

    const reading = if (asked) |request| reads(request) else false;
    // A read that could not answer without its write, or one that failed for another reason
    // while it could not write, is asked again too: the next answer is the true one.
    const missed = if (reading) response.status.code() >= 500 else runtime.refused > 0;

    if (missed) {
        answer(asked, response);
    }
}

/// Work `serve` does between requests begun; false while the site is held, when none is.
pub fn begin_between(project: *const Project) bool {
    std.debug.assert(project.connection.transaction_depth == 0);

    const latch = project.latch orelse return true;

    return latch.enter(.request);
}

pub fn end_between(project: *const Project) void {
    std.debug.assert(project.connection.transaction_depth == 0);

    if (project.latch) |latch| {
        latch.leave();
    }
}

/// Whether someone waits to hold the site: no work beside the requests is started now.
pub fn is_asked(project: *const Project) bool {
    const latch = project.latch orelse return false;

    return latch.asked();
}

/// Whether the request only reads, whatever it notes on the side. One of those that write
/// though a browser asks for them as it asks for a page does not.
fn reads(request: *const http.Request) bool {
    const path = request.path();

    std.debug.assert(path.len > 0);

    const reading = request.method() == .get or request.method() == .head;

    return reading and !starts_with_any(path, &.{ links.prefix, oauth.authorize_route });
}

/// What does more than write to the database before it would be refused: a sign-in's one-time
/// code spent at its provider, a process started, a file taken in. Refused before anything.
fn refused_unread(request: *const http.Request) bool {
    const path = request.path();

    std.debug.assert(path.len > 0);

    if (starts_with_any(path, &.{ "/auth/", "/admin/branches/" })) {
        return true;
    }

    if (request.method() == .get or request.method() == .head) {
        return false;
    }

    const command = std.mem.eql(u8, path, operator.route);

    return !command and starts_with_any(path, &.{
        "/_publr/",
        @import("clone/site.zig").pack_route,
        @import("branches/push.zig").path,
        @import("update/arriving.zig").path,
    });
}

fn starts_with_any(path: []const u8, prefixes: []const []const u8) bool {
    std.debug.assert(prefixes.len > 0);

    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) {
            return true;
        }
    }

    return false;
}

/// The answer in place of whatever was written so far, cookies included: words for a page's
/// visitor, JSON for a script.
fn answer(asked: http.App.Asked, response: *http.Response) void {
    const accepts = if (asked) |request| request.header("accept") orelse "" else "";
    const shown = std.mem.indexOf(u8, accepts, "text/html") != null;
    const headers = [_][2][]const u8{
        .{ "Content-Type", if (shown) "text/plain; charset=utf-8" else "application/json" },
        .{ "Retry-After", "1" },
        .{ header, "1" },
        .{ "Cache-Control", "no-store" },
    };

    response.headers_len = 0;
    response.status = .service_unavailable;
    response.body = if (shown) words else refusal;

    for (headers) |one| {
        response.set_header(one[0], one[1]) catch unreachable;
    }

    std.debug.assert(response.headers_len == headers.len);
}

test "a held site answers what reads; what writes is told so, and did nothing" {
    const testing = std.testing;
    const admin = @import("../adapters/admin.zig");
    const sdk = @import("../sdk.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = testing.tmpDir(.{});
    defer scratch.cleanup();
    const folder = try scratch.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ folder, "publr.db" });
    var latch: hold.Latch = try .open(testing.io, db_path);
    defer latch.close();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = testing.io,
        .latch = &latch,
    }, arena);
    flow.inner.app.around = around;

    const connection = &harness.fixture.connection;
    const setup = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    const sign_in = "POST /api/auth/sign-in HTTP/1.1\r\nHost: h\r\nOrigin: http://h\r\n" ++
        "Content-Type: application/json\r\nContent-Length: 0\r\n\r\n";
    const credentials = "{\"email\":\"ada@example.com\",\"password\":\"correct horse battery\"}";

    _ = try flow.call("POST", "/admin/setup", setup);
    // Half its life gone: the next page it opens would have it last longer.
    try connection.exec("UPDATE sessions SET expires_at = expires_at - 1728000000");

    var doors: hold.Doors = try .open(testing.io, db_path);

    try testing.expect(try doors.quiet(hold.awake_ms(testing.io)));
    try testing.expect(try doors.shut(hold.awake_ms(testing.io)));

    const page = try flow.call("GET", "/admin/content", "");

    try testing.expectEqual(.ok, page.status);
    try testing.expect(page.header(header) == null);

    const refused = [_]http.Response{
        try flow.inner.call(sign_in, credentials),
        // Refused before anything is asked of the provider, though it is a GET.
        try flow.call("GET", "/auth/google/callback?code=once&state=x", ""),
        try flow.call("POST", "/_publr/restart", ""),
    };

    for (refused) |response| {
        try testing.expectEqual(.service_unavailable, response.status);
        try testing.expectEqualStrings("1", response.header(header).?);
        try testing.expectEqualStrings("1", response.header("Retry-After").?);
        try testing.expect(response.header("Set-Cookie") == null);
        try testing.expectEqualStrings(refusal, response.body);
    }

    try testing.expect(!connection.runtime.refusing);
    try testing.expect(!begin_between(&flow.inner.project));
    try testing.expect(is_asked(&flow.inner.project));

    doors.close();

    try testing.expectEqual(.ok, (try flow.inner.call(sign_in, credentials)).status);
    try testing.expect(begin_between(&flow.inner.project));
    end_between(&flow.inner.project);

    // The two that were let in, the first kept longer only once the site was let go.
    var sessions = try connection.prepare("SELECT count(*) FROM sessions");
    defer sessions.finalize();

    try testing.expect(try sessions.step());
    try testing.expectEqual(@as(i64, 2), sessions.read_int());
}
