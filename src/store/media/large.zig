//! The library's large images, largest first: what Health › Large images lists. One
//! statement a page, continued after the last file's size and record; no row is held but
//! the page's.

const std = @import("std");
const db = @import("../../lib/db.zig");

/// 10 MiB: an image this large or larger is listed.
pub const threshold_bytes: i64 = 10 << 20;

pub const Image = struct {
    record: []const u8,
    /// The handle of the media type it is a file of.
    type: []const u8,
    filename: []const u8,
    size: i64,
    width: ?i64,
    height: ?i64,
};

/// Where a page continues: after this file, in size order.
pub const After = struct {
    size: i64,
    record: []const u8,
};

// The threshold is written into the statement, never bound: an index made only of the
// large files (`WHERE size >= <threshold>`) is used only when the condition says it. The
// page starts where the last one ended, read from the index, never counted past.
const select_sql = std.fmt.comptimePrint(
    "SELECT m.record, t.handle, m.filename, m.size, m.width, m.height " ++
        "FROM media m INDEXED BY media_large CROSS JOIN records r ON r.id = m.record " ++
        "CROSS JOIN content_types t ON t.id = r.type_id " ++
        "WHERE m.size >= {d} AND m.mime_type LIKE 'image/%' AND r.status <> 'trashed' " ++
        "AND (m.size, m.record) < (?1, ?2) " ++
        "AND (?4 = '' OR t.handle IN (SELECT value FROM json_each(?4))) " ++
        "ORDER BY m.size DESC, m.record DESC LIMIT ?3",
    .{threshold_bytes},
);

/// At most `limit` images of the threshold or more, largest first, past `after`; of the media
/// types the JSON array `types` names by handle, of every one when it is empty.
pub fn page(
    connection: *db.Db,
    arena: std.mem.Allocator,
    after: ?After,
    limit: u32,
    types: []const u8,
) db.Error![]const Image {
    std.debug.assert(limit > 0 and limit <= 1000);
    std.debug.assert(after == null or after.?.size >= 0);

    var select = try connection.prepare(select_sql);
    defer select.finalize();

    // The first page starts past every size there can be.
    const from = after orelse After{
        .size = std.math.maxInt(i64),
        .record = "",
    };

    try select.bind_int(1, from.size);
    try select.bind_text(2, from.record);
    try select.bind_int(3, limit);
    try select.bind_text(4, types);

    var found: std.ArrayList(Image) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(Image, arena));
    }

    std.debug.assert(found.items.len <= limit);

    return found.items;
}

/// For the tests: a file, of the library's own type unless told, its record published or in
/// the trash.
pub const fixture = struct {
    pub const File = struct {
        record: []const u8,
        filename: []const u8,
        mime_type: []const u8,
        size: i64,
        trashed: bool = false,
        type: []const u8 = "media",
    };

    pub fn add(connection: *db.Db, file: File) !void {
        std.debug.assert(file.record.len > 0);
        std.debug.assert(file.size >= 0);

        var insert = try connection.prepare(
            "INSERT INTO records (id, type_id, status, changed, version, created_at, " ++
                "updated_at) SELECT ?1, id, ?2, 0, 1, 0, 0 FROM content_types " ++
                "WHERE handle = ?3",
        );
        defer insert.finalize();

        try insert.bind_text(1, file.record);
        try insert.bind_text(2, if (file.trashed) "trashed" else "published");
        try insert.bind_text(3, file.type);
        try insert.exec();

        try @import("../media.zig").insert(connection, .{
            .record = file.record,
            .filename = file.filename,
            .mime_type = file.mime_type,
            .size = file.size,
            .width = 6000,
            .height = 4000,
            .storage_key = file.filename,
            .hash = &@as([64]u8, @splat('a')),
            .private = false,
            .created_at = 1,
        });
    }
};

test "large images: a page reads its own index in order, nothing sorted after" {
    var memory: db.testing.Fixture = undefined;
    try memory.init();
    defer memory.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var plan = try memory.connection.prepare("EXPLAIN QUERY PLAN " ++ select_sql);
    defer plan.finalize();

    try plan.bind_int(1, std.math.maxInt(i64));
    try plan.bind_text(2, "");
    try plan.bind_int(3, 200);
    try plan.bind_text(4, "[\"media\"]");

    var indexed = false;

    while (try plan.step()) {
        const step = try plan.read(struct {
            id: i64,
            parent: i64,
            unused: i64,
            detail: []const u8,
        }, arena);

        try std.testing.expect(std.mem.indexOf(u8, step.detail, "TEMP B-TREE") == null);
        try std.testing.expect(std.mem.indexOf(u8, step.detail, "SCAN m ") == null);
        indexed = indexed or std.mem.indexOf(u8, step.detail, "INDEX media_large") != null;
    }

    try std.testing.expect(indexed);
}
