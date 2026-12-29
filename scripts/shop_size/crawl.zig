//! Every admin page a person can reach by clicking: from `/admin`, each `href` into the admin
//! on a page is followed, so plugins' pages and every tab are found without a list to keep.
//! Addresses that differ only in an id (`/admin/content/<id>`) are one route: a few of each
//! are asked for, not all 7,827 products.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Addresses asked for of one route (its ids and query values aside).
pub const per_route_max: u32 = 2;
/// Addresses asked for of one path, whatever their queries: a list's filters and sorts
/// make thousands of combinations, the page is the same.
pub const per_path_max: u32 = 6;
/// Admin pages asked for in all, a bound well past what the admin has.
pub const pages_max: u32 = 2_000;

pub const Queue = struct {
    arena: Allocator,
    /// The copy's prefix (`/branches/<name>`), or empty for the site.
    prefix: []const u8,
    waiting: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    routes: std.StringHashMapUnmanaged(u32) = .empty,
    paths: std.StringHashMapUnmanaged(u32) = .empty,
    taken: u32 = 0,

    /// Queues `path` (under the prefix) unless it was seen or its route has enough.
    pub fn offer(queue: *Queue, path: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(queue.taken <= pages_max);

        if (!std.mem.startsWith(u8, path, queue.prefix)) {
            return;
        }

        const own = path[queue.prefix.len..];
        const admin = std.mem.eql(u8, own, "/admin") or std.mem.startsWith(u8, own, "/admin/") or
            std.mem.startsWith(u8, own, "/admin?");

        if (!admin or skipped(own) or queue.seen.contains(path)) {
            return;
        }

        const route = try route_of(queue.arena, own);
        const bare = route[0 .. std.mem.indexOfScalar(u8, route, '?') orelse route.len];
        const counted = try queue.routes.getOrPutValue(queue.arena, route, 0);
        const of_path = try queue.paths.getOrPutValue(queue.arena, bare, 0);

        const full = counted.value_ptr.* >= per_route_max or of_path.value_ptr.* >= per_path_max;

        if (full or queue.seen.count() >= pages_max) {
            return;
        }

        counted.value_ptr.* += 1;
        of_path.value_ptr.* += 1;
        try queue.seen.put(queue.arena, path, {});
        try queue.waiting.append(queue.arena, path);
    }

    pub fn next(queue: *Queue) ?[]const u8 {
        std.debug.assert(queue.taken <= queue.seen.count());
        std.debug.assert(queue.waiting.items.len <= pages_max);

        if (queue.taken == queue.waiting.items.len) {
            return null;
        }

        defer queue.taken += 1;

        return queue.waiting.items[queue.taken];
    }

    /// Every admin address on the page, HTML entities in it undone (`&amp;`).
    pub fn offer_links(queue: *Queue, body: []const u8) !void {
        std.debug.assert(body.len < 1 << 30);
        std.debug.assert(queue.prefix.len < 256);

        var rest = body;

        while (std.mem.indexOf(u8, rest, "href=\"")) |at| {
            rest = rest[at + 6 ..];

            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            const link = rest[0..end];

            rest = rest[end..];

            if (link.len == 0 or link[0] != '/') {
                continue;
            }

            try queue.offer(try unescaped(queue.arena, link));
        }
    }
};

/// What the walk never asks for: signing out, one-time sign-ins, files to download.
fn skipped(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');

    const never = [_][]const u8{ "/admin/logout", "/admin/login", "/admin/setup", "download" };

    for (never) |word| {
        if (std.mem.indexOf(u8, path, word) != null) {
            return true;
        }
    }

    return false;
}

/// The path with each id (a segment of digits, or of 16 or more letters and digits)
/// written `:id`, and each query value left out.
pub fn route_of(arena: Allocator, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');

    var out: std.Io.Writer.Allocating = .init(arena);
    const query_at = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
    var segments = std.mem.tokenizeScalar(u8, path[0..query_at], '/');

    while (segments.next()) |segment| {
        try out.writer.writeByte('/');
        try out.writer.writeAll(if (is_id(segment)) ":id" else segment);
    }

    if (query_at < path.len) {
        var pairs = std.mem.tokenizeScalar(u8, path[query_at + 1 ..], '&');
        var first = true;

        while (pairs.next()) |pair| : (first = false) {
            const key = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];

            try out.writer.writeAll(if (first) "?" else "&");
            try out.writer.writeAll(key);
        }
    }

    return out.written();
}

fn is_id(segment: []const u8) bool {
    std.debug.assert(segment.len > 0);
    std.debug.assert(segment.len < 1 << 16);

    var digits = true;

    for (segment) |char| {
        if (!std.ascii.isAlphanumeric(char)) {
            return false;
        }

        if (!std.ascii.isDigit(char)) {
            digits = false;
        }
    }

    const mixed = segment.len >= 16 and std.mem.indexOfAny(u8, segment, "0123456789") != null;

    return digits or mixed;
}

fn unescaped(arena: Allocator, link: []const u8) ![]const u8 {
    std.debug.assert(link.len > 0);
    std.debug.assert(link.len < 1 << 16);

    if (std.mem.indexOf(u8, link, "&amp;") == null) {
        return link;
    }

    return std.mem.replaceOwned(u8, arena, link, "&amp;", "&");
}

test "addresses that differ in an id or a query value are one route" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();

    try std.testing.expectEqualStrings(
        "/admin/content/:id/revisions/:id",
        try route_of(arena, "/admin/content/01a2863004af0000b1152d92/revisions/3"),
    );
    try std.testing.expectEqualStrings(
        "/admin/content?type&page",
        try route_of(arena, "/admin/content?type=products.product&page=2"),
    );

    var queue: Queue = .{
        .arena = arena,
        .prefix = "/branches/b",
    };

    try queue.offer_links("<a href=\"/branches/b/admin/content/01a2863004af0000b1152d92\">" ++
        "<a href=\"/branches/b/admin/content/01a2863004af0000b1152d93\">" ++
        "<a href=\"/branches/b/admin/content/01a2863004af0000b1152d94\">" ++
        "<a href=\"/admin/content\"><a href=\"/branches/b/admin/logout\">" ++
        "<a href=\"/branches/b/admin/content?type=x&amp;page=2\">");

    try std.testing.expectEqual(@as(usize, 3), queue.waiting.items.len);
    const last = queue.waiting.items[2];

    try std.testing.expectEqualStrings("/branches/b/admin/content?type=x&page=2", last);
}
