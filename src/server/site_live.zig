//! The site's pages told the moment what their islands show changes, each over one
//! WebSocket at `<mount>/_live`: a page says which keys an island read (`watch <island>
//! <revision> <key> <key>…`, `forget <island>`), and when the change log moves past that
//! revision with one of them, the server says `changed <island>`; the page draws the island
//! again and watches it anew. Nothing on the page asks on a timer.
//!
//! The change log is written by every process on the site's database (`serve`, `queue-run`,
//! a command): the server reads its revision on each turn of its loop, one row, and only
//! while a page watches.
const std = @import("std");
const http = @import("../lib/http.zig");
const deps = @import("../lib/deps.zig");

const websocket = http.websocket;

/// Open pages watching, at most; one more is refused until one closes.
pub const pages_max: u32 = 256;
/// Islands one page watches, at most.
pub const islands_max: u32 = 32;
/// Keys one island watches, at most: past it, any change redraws it.
pub const keys_max: u32 = 256;
/// The longest island id a page names.
const island_len_max: u32 = 64;
/// The longest message a page sends.
const message_len_max: u32 = 64 << 10;
/// A static island's revision before the server read the published log for it.
const unread: u64 = std.math.maxInt(u64);

const Island = struct {
    id: []u8,
    /// The revision it was drawn at.
    since: u64,
    /// What it read; empty with `all`.
    keys: [][]u8,
    /// It read more than `keys_max` keys: any change redraws it.
    all: bool,
    /// A static island: `keys` is its built file's address, watched in the published log.
    built: bool = false,
};

pub const Page = struct {
    hub: *Hub,
    used: bool = false,
    connection: ?websocket.Connection = null,
    islands: std.ArrayList(Island) = .empty,

    fn forget(page: *Page, id: []const u8) void {
        std.debug.assert(page.used);

        var index: usize = 0;

        while (index < page.islands.items.len) {
            if (std.mem.eql(u8, page.islands.items[index].id, id)) {
                free_island(page.hub.gpa, page.islands.items[index]);
                _ = page.islands.swapRemove(index);
            } else {
                index += 1;
            }
        }
    }

    fn clear(page: *Page) void {
        std.debug.assert(page.used);

        for (page.islands.items) |island| {
            free_island(page.hub.gpa, island);
        }

        page.islands.deinit(page.hub.gpa);
        page.islands = .empty;
    }
};

pub const Hub = struct {
    gpa: std.mem.Allocator,
    pages: []Page = &.{},
    /// The revision every watch was last compared with.
    seen: u64 = 0,
    /// A watch came in since the last turn: compare it even if the log did not move.
    fresh: bool = false,
    /// The published log's revision every static island was last compared with.
    published_seen: u64 = 0,
    watching: u32 = 0,

    pub fn init(hub: *Hub) !void {
        std.debug.assert(hub.pages.len == 0);

        hub.pages = try hub.gpa.alloc(Page, pages_max);

        for (hub.pages) |*page| {
            page.* = .{
                .hub = hub,
            };
        }
    }

    pub fn deinit(hub: *Hub) void {
        std.debug.assert(hub.pages.len == 0 or hub.pages.len == pages_max);

        for (hub.pages) |*page| {
            if (page.used) {
                page.clear();
            }
        }

        hub.gpa.free(hub.pages);
        hub.pages = &.{};
    }

    /// A page for one connection, while one is free.
    pub fn take(hub: *Hub) ?*Page {
        std.debug.assert(hub.pages.len == pages_max);

        for (hub.pages) |*page| {
            if (!page.used) {
                page.used = true;
                page.connection = null;
                page.islands = .empty;

                return page;
            }
        }

        return null;
    }

    /// A taken page given back unused: its upgrade did not happen.
    pub fn give_back(hub: *Hub, page: *Page) void {
        std.debug.assert(page.used);
        std.debug.assert(page.hub == hub);

        page.used = false;
    }

    /// The handlers a taken page's connection runs with.
    pub fn handlers(page: *Page) websocket.Handlers {
        std.debug.assert(page.used);

        return .{
            .on_message = &heard,
            .on_open = &opened,
            .on_close = &closed,
            .ctx = page,
        };
    }

    /// One turn of the server's loop: when the change log moved, or a watch came in, each
    /// island whose keys changed after its revision is told, and forgotten until the page
    /// watches it again.
    pub fn tick(hub: *Hub, index: *deps.Index, scratch: std.mem.Allocator) void {
        std.debug.assert(hub.pages.len == pages_max);

        if (hub.watching == 0) {
            return;
        }

        const revision = index.revision() catch |err| {
            std.log.warn("live: the change log not read: {t}", .{err});
            return;
        };
        const published = index.published_revision() catch |err| {
            std.log.warn("live: the published log not read: {t}", .{err});
            return;
        };

        if (revision == hub.seen and published == hub.published_seen and !hub.fresh) {
            return;
        }

        hub.fresh = false;
        hub.tell_changed(index, scratch, revision) catch |err| {
            std.log.warn("live: the changes not read: {t}", .{err});
        };
        hub.tell_built(index, scratch, published) catch |err| {
            std.log.warn("live: the published files not read: {t}", .{err});
        };
    }

    fn tell_changed(
        hub: *Hub,
        index: *deps.Index,
        scratch: std.mem.Allocator,
        revision: u64,
    ) !void {
        std.debug.assert(hub.pages.len == pages_max);

        const earliest = hub.oldest(false) orelse {
            hub.seen = revision;
            return;
        };
        const changes = try index.changes_since(scratch, earliest);

        hub.seen = changes.revision;
        hub.tell_all(false, changes.revision, changes.reset, changes.keys);
    }

    /// Static islands: a rebuild that changed one's file names `<app>:<address>`; one that
    /// published a whole app names the app.
    fn tell_built(
        hub: *Hub,
        index: *deps.Index,
        scratch: std.mem.Allocator,
        published: u64,
    ) !void {
        std.debug.assert(hub.pages.len == pages_max);

        // Islands the log was never read for start from where it is now.
        for (hub.pages) |*page| {
            if (!page.used) continue;

            for (page.islands.items) |*island| {
                if (island.built and island.since == unread) island.since = published;
            }
        }

        const earliest = hub.oldest(true) orelse {
            hub.published_seen = published;
            return;
        };
        const found = try index.published_since(scratch, earliest);
        var reset = found.reset;
        const addresses = try scratch.alloc([]const u8, found.names.len);

        for (found.names, addresses) |name, *address| {
            const colon = std.mem.indexOfScalar(u8, name, ':');

            address.* = if (colon) |at| name[at + 1 ..] else "";
            reset = reset or colon == null;
        }

        hub.published_seen = found.revision;
        hub.tell_all(true, found.revision, reset, addresses);
    }

    fn tell_all(
        hub: *Hub,
        built: bool,
        revision: u64,
        reset: bool,
        keys: []const []const u8,
    ) void {
        std.debug.assert(hub.pages.len == pages_max);

        for (hub.pages) |*page| {
            if (page.used and page.connection != null) {
                tell(page, built, revision, reset, keys);
            }
        }
    }

    /// The earliest revision a watched island of the kind was drawn at; null with none.
    fn oldest(hub: *const Hub, built: bool) ?u64 {
        std.debug.assert(hub.pages.len == pages_max);

        var found: ?u64 = null;

        for (hub.pages) |*page| {
            if (!page.used) {
                continue;
            }

            for (page.islands.items) |island| {
                if (island.built != built or island.since == unread) continue;

                found = if (found) |known| @min(known, island.since) else island.since;
            }
        }

        return found;
    }
};

/// Each of `page`'s islands of the kind one of whose keys changed is told, and forgotten.
fn tell(page: *Page, built: bool, revision: u64, reset: bool, keys: []const []const u8) void {
    std.debug.assert(page.used);

    const connection = page.connection orelse return;
    var index: usize = 0;

    while (index < page.islands.items.len) {
        const island = page.islands.items[index];
        const moved = island.built == built and island.since != unread and revision > island.since;

        if (!moved or !(reset or island.all or read_any(island.keys, keys))) {
            index += 1;
            continue;
        }

        var buffer: [island_len_max + 16]u8 = undefined;
        const said = std.fmt.bufPrint(&buffer, "changed {s}", .{island.id}) catch unreachable;

        connection.send_text(said) catch |err| {
            std.log.info("live: a page is gone ({t})", .{err});
            return;
        };

        free_island(page.hub.gpa, island);
        _ = page.islands.swapRemove(index);
        page.hub.watching -= 1;
    }
}

fn read_any(read: []const []u8, changed: []const []const u8) bool {
    std.debug.assert(read.len <= keys_max);

    for (read) |key| {
        for (changed) |each| {
            if (std.mem.eql(u8, key, each)) {
                return true;
            }
        }
    }

    return false;
}

fn free_keys(gpa: std.mem.Allocator, keys: *std.ArrayList([]u8)) void {
    std.debug.assert(keys.items.len <= keys_max);

    for (keys.items) |key| {
        gpa.free(key);
    }

    keys.deinit(gpa);
}

fn free_island(gpa: std.mem.Allocator, island: Island) void {
    std.debug.assert(island.id.len > 0);

    for (island.keys) |key| {
        gpa.free(key);
    }

    gpa.free(island.keys);
    gpa.free(island.id);
}

fn page_of(context: ?*anyopaque) *Page {
    return @ptrCast(@alignCast(context.?));
}

fn opened(connection: websocket.Connection, context: ?*anyopaque) void {
    const page = page_of(context);

    std.debug.assert(page.used);

    page.connection = connection;
}

fn closed(connection: websocket.Connection, context: ?*anyopaque) void {
    const page = page_of(context);

    std.debug.assert(page.used);
    _ = connection;

    page.hub.watching -= @intCast(page.islands.items.len);
    page.clear();
    page.connection = null;
    page.used = false;
}

/// `watch <island> <revision> <key>…` or `forget <island>`; anything else is ignored.
fn heard(connection: websocket.Connection, message: websocket.Message, context: ?*anyopaque) void {
    const page = page_of(context);

    std.debug.assert(page.used);
    _ = connection;

    if (message.data.len == 0 or message.data.len > message_len_max) {
        return;
    }

    var words = std.mem.tokenizeScalar(u8, message.data, ' ');
    const verb = words.next() orelse return;
    const id = words.next() orelse return;

    if (id.len > island_len_max) {
        return;
    }

    const before = page.islands.items.len;

    page.forget(id);
    page.hub.watching -= @intCast(before - page.islands.items.len);

    if (std.mem.eql(u8, verb, "watch-built")) {
        const key = words.next() orelse return;
        var address: [island_len_max + 16]u8 = undefined;
        const built = std.fmt.bufPrint(&address, "/_islands/{s}", .{key}) catch return;
        var only = std.mem.tokenizeScalar(u8, built, ' ');

        watch(page, id, unread, &only) catch |err| {
            std.log.info("live: a watch not kept ({t})", .{err});
            return;
        };
        page.islands.items[page.islands.items.len - 1].built = true;

        return;
    }

    if (!std.mem.eql(u8, verb, "watch")) {
        return;
    }

    const since = std.fmt.parseInt(u64, words.next() orelse return, 10) catch return;

    watch(page, id, since, &words) catch |err| {
        std.log.info("live: a watch not kept ({t})", .{err});
    };
}

fn watch(page: *Page, id: []const u8, since: u64, words: anytype) !void {
    std.debug.assert(id.len > 0);

    if (page.islands.items.len >= islands_max) {
        return error.TooManyIslands;
    }

    const gpa = page.hub.gpa;
    var keys: std.ArrayList([]u8) = .empty;
    var all = false;

    errdefer free_keys(gpa, &keys);

    while (words.next()) |key| {
        if (keys.items.len == keys_max) {
            all = true;
            break;
        }

        try keys.append(gpa, try gpa.dupe(u8, key));
    }

    const owned_id = try gpa.dupe(u8, id);
    errdefer gpa.free(owned_id);

    try page.islands.append(gpa, .{
        .id = owned_id,
        .since = since,
        .keys = try keys.toOwnedSlice(gpa),
        .all = all,
    });
    page.hub.watching += 1;
    page.hub.fresh = true;
}

test "an island is told once when a key it read changes, and not for another" {
    var hub: Hub = .{
        .gpa = std.testing.allocator,
    };

    try hub.init();
    defer hub.deinit();

    const page = hub.take().?;
    var words = std.mem.tokenizeScalar(u8, "record:a record:b", ' ');

    try watch(page, "cart", 3, &words);
    try std.testing.expectEqual(@as(u32, 1), hub.watching);
    try std.testing.expect(read_any(page.islands.items[0].keys, &.{"record:b"}));
    try std.testing.expect(!read_any(page.islands.items[0].keys, &.{"record:c"}));

    page.forget("cart");
    hub.watching -= 1;
    try std.testing.expectEqual(@as(usize, 0), page.islands.items.len);
    page.clear();
    hub.give_back(page);
}
