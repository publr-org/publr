//! Notifications (`notifications`): what a plugin or core tells the people in the admin,
//! under the bell, beside the runs of background work. Each is for a person, a role, or
//! everyone in the admin (both empty); written once, in the transaction of what it tells of.
//! Read per person by a moment (`notification.read`), not row by row. The newest
//! `kept_max` are kept.
const std = @import("std");
const db = @import("../lib/db.zig");

pub const Error = db.Error || error{OutOfMemory};

pub const title_len_max: u32 = 120;
pub const text_len_max: u32 = 500;
pub const link_len_max: u32 = 500;
pub const list_max: u32 = 100;
/// How many are kept; older ones are forgotten as new ones come.
pub const kept_max: u32 = 1000;

pub const Notification = struct {
    id: i64,
    /// The plugin that sent it; empty for core.
    owner: []const u8,
    title: []const u8,
    text: []const u8,
    link: []const u8,
    for_person: []const u8,
    for_role: []const u8,
    created_at: i64,
};

const columns = "id, owner, title, text, link, for_person, for_role, created_at";

pub const Added = struct {
    owner: []const u8,
    title: []const u8,
    text: []const u8 = "",
    link: []const u8 = "",
    for_person: []const u8 = "",
    for_role: []const u8 = "",
    now_ms: i64,
};

/// A notification sent; answers its id. The oldest past `kept_max` are forgotten.
pub fn add(connection: *db.Db, added: Added) db.Error!i64 {
    std.debug.assert(added.title.len > 0 and added.title.len <= title_len_max);
    std.debug.assert(added.for_person.len == 0 or added.for_role.len == 0);

    var insert = try connection.prepare(
        "INSERT INTO notifications (owner, title, text, link, for_person, for_role, " ++
            "created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) RETURNING id",
    );
    defer insert.finalize();

    try insert.bind_text(1, added.owner);
    try insert.bind_text(2, added.title);
    try insert.bind_text(3, added.text);
    try insert.bind_text(4, added.link);
    try insert.bind_text(5, added.for_person);
    try insert.bind_text(6, added.for_role);
    try insert.bind_int(7, added.now_ms);

    if (!try insert.step()) {
        return error.Sqlite;
    }

    const id = insert.read_int();

    var forget = try connection.prepare(
        "DELETE FROM notifications WHERE id <= " ++
            "(SELECT id FROM notifications ORDER BY id DESC LIMIT 1 OFFSET ?1)",
    );
    defer forget.finalize();

    try forget.bind_int(1, kept_max);
    try forget.exec();

    return id;
}

/// The newest for one person: sent to them, to everyone, or to a role in `roles`.
pub fn list_for(
    connection: *db.Db,
    arena: std.mem.Allocator,
    person: []const u8,
    roles: []const []const u8,
    limit: u32,
) Error![]const Notification {
    std.debug.assert(limit > 0 and limit <= list_max);
    std.debug.assert(person.len > 0);

    // The roles as one JSON array, read back with `json_each`: any number in one statement.
    const held = try std.json.Stringify.valueAlloc(arena, roles, .{});
    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM notifications WHERE for_person = ?1 OR " ++
            "(for_person = '' AND (for_role = '' OR for_role IN " ++
            "(SELECT value FROM json_each(?2)))) ORDER BY id DESC LIMIT ?3",
    );
    defer select.finalize();

    try select.bind_text(1, person);
    try select.bind_text(2, held);
    try select.bind_int(3, limit);

    var found: std.ArrayList(Notification) = .empty;

    while (try select.step()) {
        std.debug.assert(found.items.len < limit);
        try found.append(arena, try select.read(Notification, arena));
    }

    return found.items;
}

test "a notification reaches its person, its role and everyone, and no one else" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const connection = &fixture.connection;

    _ = try add(connection, .{
        .owner = "shop",
        .title = "For everyone",
        .now_ms = 1,
    });
    _ = try add(connection, .{
        .owner = "shop",
        .title = "For Ann",
        .for_person = "ann",
        .now_ms = 2,
    });
    _ = try add(connection, .{
        .owner = "shop",
        .title = "For editors",
        .for_role = "editor",
        .now_ms = 3,
    });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const ann = try list_for(connection, arena, "ann", &.{"author"}, 10);
    const bob = try list_for(connection, arena, "bob", &.{"editor"}, 10);

    try std.testing.expectEqual(@as(usize, 2), ann.len);
    try std.testing.expectEqualStrings("For Ann", ann[0].title);
    try std.testing.expectEqual(@as(usize, 2), bob.len);
    try std.testing.expectEqualStrings("For editors", bob[0].title);
    try std.testing.expectEqualStrings("For everyone", bob[1].title);
}
