//! The `media` table: the facts of each file in the library, one row per `media` record.
//! Listing with the explorer's filters and counts is `media/list.zig`.

const std = @import("std");
const db = @import("../lib/db.zig");

pub const list = @import("media/list.zig");
pub const large = @import("media/large.zig");

pub const Row = struct {
    record: []const u8,
    filename: []const u8,
    mime_type: []const u8,
    size: i64,
    width: ?i64,
    height: ?i64,
    storage_key: []const u8,
    hash: []const u8,
    private: bool,
    created_at: i64,
    /// Taken in from the media folder and not yet looked at by anyone.
    unreviewed: bool = false,
    /// Its file is no longer in the folder.
    missing: bool = false,
    /// Its bytes are on their way (`media.import`); `filled` once they came.
    pending: bool = false,
    /// Who sent it, when a signed-in visitor did: they open it too.
    sender: []const u8 = "",
    /// The vault its bytes are sealed in; empty when they are in clear.
    vault: []const u8 = "",
    /// Which key opens it, as hex (`sealed_file.holder_of`); empty when in clear.
    holder: []const u8 = "",
};

const columns = "record, filename, mime_type, size, width, height, storage_key, hash, " ++
    "private, created_at, unreviewed, missing, pending, sender, vault, holder";

pub fn insert(connection: *db.Db, row: Row) db.Error!void {
    std.debug.assert(row.record.len > 0 and row.storage_key.len > 0);
    std.debug.assert(row.size >= 0);

    var statement = try connection.prepare(
        "INSERT INTO media (" ++ columns ++ ") VALUES " ++
            "(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
    );
    defer statement.finalize();

    try statement.bind_text(1, row.record);
    try statement.bind_text(2, row.filename);
    try statement.bind_text(3, row.mime_type);
    try statement.bind_int(4, row.size);
    try bind_optional_int(&statement, 5, row.width);
    try bind_optional_int(&statement, 6, row.height);
    try statement.bind_text(7, row.storage_key);
    try statement.bind_text(8, row.hash);
    try statement.bind_int(9, @intFromBool(row.private));
    try statement.bind_int(10, row.created_at);
    try statement.bind_int(11, @intFromBool(row.unreviewed));
    try statement.bind_int(12, @intFromBool(row.missing));
    try statement.bind_int(13, @intFromBool(row.pending));
    try statement.bind_text(14, row.sender);
    try statement.bind_text(15, row.vault);
    try statement.bind_text(16, row.holder);
    try statement.exec();
}

fn bind_optional_int(statement: *db.Statement, index: u31, value: ?i64) db.Error!void {
    std.debug.assert(index > 0);
    std.debug.assert(value == null or value.? >= 0);

    if (value) |known| {
        return statement.bind_int(index, known);
    }

    return statement.bind_null(index);
}

pub fn get(connection: *db.Db, arena: std.mem.Allocator, record: []const u8) db.Error!?Row {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (record.len == 0 or record.len > 128) {
        return null;
    }

    std.debug.assert(record.len > 0);
    std.debug.assert(record.len <= 128);

    var select = try connection.prepare("SELECT " ++ columns ++ " FROM media WHERE record = ?1");
    defer select.finalize();

    try select.bind_text(1, record);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

/// The handle of the media type a file is of.
pub fn type_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    record: []const u8,
) db.Error!?[]const u8 {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (record.len == 0 or record.len > 128) {
        return null;
    }

    std.debug.assert(record.len > 0);
    std.debug.assert(record.len <= 128);

    var select = try connection.prepare(
        "SELECT c.handle FROM records r JOIN content_types c ON c.id = r.type_id " ++
            "WHERE r.id = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, record);

    if (!try select.step()) {
        return null;
    }

    const Found = struct {
        handle: []const u8,
    };

    return (try select.read(Found, arena)).handle;
}

pub fn by_key(connection: *db.Db, arena: std.mem.Allocator, key: []const u8) db.Error!?Row {
    // A caller's text: no row is kept under an empty key or one longer than any.
    if (key.len == 0 or key.len > 256) {
        return null;
    }

    std.debug.assert(key.len > 0);
    std.debug.assert(key.len <= 256);

    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM media WHERE storage_key = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, key);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

pub fn set_private(connection: *db.Db, record: []const u8, private: bool) db.Error!void {
    std.debug.assert(record.len > 0);
    std.debug.assert(record.len <= 128);

    var update = try connection.prepare("UPDATE media SET private = ?2 WHERE record = ?1");
    defer update.finalize();

    try update.bind_text(1, record);
    try update.bind_int(2, @intFromBool(private));
    try update.exec();
}

/// The id of the type a file's record is of; null when there is no such record.
pub fn type_id_of(
    connection: *db.Db,
    arena: std.mem.Allocator,
    record: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(record.len > 0 and record.len <= 128);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT type_id FROM records WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, record);

    if (!try select.step()) {
        return null;
    }

    const Row_ = struct {
        type_id: []const u8,
    };

    return (try select.read(Row_, arena)).type_id;
}

/// A plugin's own media type, with how many files it holds.
pub const OwnType = struct {
    id: []const u8,
    handle: []const u8,
    name: []const u8,
    count: i64,
};

/// The media types besides the library's (plugins' own: a job board's CVs), by name.
pub fn own_types(
    connection: *db.Db,
    arena: std.mem.Allocator,
    library: []const u8,
) db.Error![]OwnType {
    std.debug.assert(library.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT c.id, c.handle, c.name, " ++
            "(SELECT coalesce(sum(n), 0) FROM record_statuses WHERE type_id = c.id) AS count " ++
            "FROM content_types c " ++
            "WHERE json_extract(c.definition, '$.kind') = 'media' AND c.handle != ?1 " ++
            "ORDER BY c.name LIMIT 64",
    );
    defer select.finalize();

    try select.bind_text(1, library);

    var rows: std.ArrayList(OwnType) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(OwnType, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// The newest files of a media type, at most 200.
pub fn of_type(connection: *db.Db, arena: std.mem.Allocator, type_id: []const u8) db.Error![]Row {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT " ++ prefixed ++ " FROM records r INDEXED BY records_by_id " ++
            "CROSS JOIN media m ON m.record = r.id " ++
            "WHERE r.type_id = ?1 ORDER BY r.id DESC LIMIT 200",
    );
    defer select.finalize();

    try select.bind_text(1, type_id);

    var rows: std.ArrayList(Row) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Row, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

const prefixed = "m.record, m.filename, m.mime_type, m.size, m.width, m.height, " ++
    "m.storage_key, m.hash, m.private, m.created_at, m.unreviewed, m.missing, m.pending, " ++
    "m.sender, m.vault, m.holder";

/// A file sealed for a holder's key, as its holder lists it.
pub const Held = struct {
    storage_key: []const u8,
    size: i64,
    created_at: i64,
};

pub const held_max: u32 = 100;

/// The files sealed for the key whose holder is `holder` (hex), newest first.
pub fn held_by(connection: *db.Db, arena: std.mem.Allocator, holder: []const u8) db.Error![]Held {
    std.debug.assert(holder.len == 32);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare(
        "SELECT storage_key, size, created_at FROM media WHERE holder = ?1 " ++
            "ORDER BY created_at DESC LIMIT 100",
    );
    defer select.finalize();

    try select.bind_text(1, holder);

    var rows: std.ArrayList(Held) = .empty;

    while (try select.step()) {
        std.debug.assert(rows.items.len < held_max);
        rows.append(arena, try select.read(Held, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

/// The signed-in visitor who sent the file: they open it too.
pub fn set_sender(connection: *db.Db, record: []const u8, sender: []const u8) db.Error!void {
    std.debug.assert(record.len > 0 and record.len <= 128);
    std.debug.assert(sender.len > 0 and sender.len <= 128);

    var update = try connection.prepare("UPDATE media SET sender = ?2 WHERE record = ?1");
    defer update.finalize();

    try update.bind_text(1, record);
    try update.bind_text(2, sender);
    try update.exec();
}

/// Someone has looked at the files: they leave the unreviewed ones.
pub fn reviewed(connection: *db.Db, records: []const []const u8) db.Error!void {
    std.debug.assert(records.len <= 1 << 16);

    var update = try connection.prepare("UPDATE media SET unreviewed = 0 WHERE record = ?1");
    defer update.finalize();

    for (records) |record| {
        std.debug.assert(record.len > 0);

        update.reset();
        try update.bind_text(1, record);
        try update.exec();
    }
}

pub fn set_missing(connection: *db.Db, record: []const u8, missing: bool) db.Error!void {
    std.debug.assert(record.len > 0);
    std.debug.assert(record.len <= 128);

    var update = try connection.prepare("UPDATE media SET missing = ?2 WHERE record = ?1");
    defer update.finalize();

    try update.bind_text(1, record);
    try update.bind_int(2, @intFromBool(missing));
    try update.exec();
}

/// A Pending file's facts, once its bytes came.
pub const Facts = struct {
    size: i64,
    width: ?i64,
    height: ?i64,
    hash: []const u8,
};

pub fn filled(connection: *db.Db, record: []const u8, facts: Facts) db.Error!void {
    std.debug.assert(record.len > 0);
    std.debug.assert(facts.size > 0 and facts.hash.len > 0);

    var update = try connection.prepare(
        "UPDATE media SET size = ?2, width = ?3, height = ?4, hash = ?5, missing = 0, " ++
            "pending = 0 " ++
            "WHERE record = ?1",
    );
    defer update.finalize();

    try update.bind_text(1, record);
    try update.bind_int(2, facts.size);
    try bind_optional_int(&update, 3, facts.width);
    try bind_optional_int(&update, 4, facts.height);
    try update.bind_text(5, facts.hash);
    try update.exec();
}

pub const Kept = struct {
    record: []const u8,
    storage_key: []const u8,
    missing: bool,
};

/// A page of the library's files by record, after `after`: where each is kept.
pub fn kept_after(
    connection: *db.Db,
    arena: std.mem.Allocator,
    after: []const u8,
    limit: u32,
) db.Error![]const Kept {
    std.debug.assert(limit > 0 and limit <= 10_000);
    std.debug.assert(after.len <= 128);

    var select = try connection.prepare(
        "SELECT record, storage_key, missing FROM media WHERE record > ?1 " ++
            "ORDER BY record LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_text(1, after);
    try select.bind_int(2, limit);

    var found: std.ArrayList(Kept) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(Kept, arena));
    }

    return found.items;
}

/// Whether some file already holds these exact bytes: an upload of the same file twice.
pub fn by_hash(connection: *db.Db, arena: std.mem.Allocator, hash: []const u8) db.Error!?Row {
    std.debug.assert(hash.len == 64);
    std.debug.assert(std.mem.indexOfScalar(u8, hash, 0) == null);

    var select = try connection.prepare(
        "SELECT " ++ columns ++ " FROM media WHERE hash = ?1 ORDER BY created_at LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, hash);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Row, arena);
}

pub const Focal = struct {
    across: ?i64,
    down: ?i64,
};

/// The focal point written on a file's live record, for cropping around it.
pub fn focal(connection: *db.Db, arena: std.mem.Allocator, record: []const u8) db.Error!Focal {
    std.debug.assert(record.len > 0);
    std.debug.assert(record.len <= 128);

    var select = try connection.prepare(
        "SELECT (SELECT value FROM record_values WHERE record = ?1 AND slot = 'live' " ++
            "AND field = 'focal_x' AND ordinal = 0), (SELECT value FROM record_values " ++
            "WHERE record = ?1 AND slot = 'live' AND field = 'focal_y' AND ordinal = 0)",
    );
    defer select.finalize();

    try select.bind_text(1, record);

    const stepped = try select.step();

    std.debug.assert(stepped);

    return try select.read(Focal, arena);
}

/// The title and alt text written on a file's live record: in the page's language
/// (`title@language=pl`, `alt@language=pl`) and the main one; null for one not written.
pub const Words = struct {
    title: ?[]const u8,
    alt: ?[]const u8,
    main_title: ?[]const u8,
    main_alt: ?[]const u8,
};

/// `Words` of `record`, under the field keys of the page's language (`title_key`,
/// `alt_key`; the main ones when the page is in the main language). One statement.
pub fn words(
    connection: *db.Db,
    arena: std.mem.Allocator,
    record: []const u8,
    title_key: []const u8,
    alt_key: []const u8,
) db.Error!Words {
    std.debug.assert(record.len > 0 and record.len <= 128);
    std.debug.assert(title_key.len > 0 and alt_key.len > 0);

    const one = "(SELECT value FROM record_values WHERE record = ?1 AND slot = 'live' " ++
        "AND kind = 'text' AND ordinal = 0 AND field = ";
    var select = try connection.prepare("SELECT " ++ one ++ "?2), " ++ one ++ "?3), " ++
        one ++ "'title'), " ++ one ++ "'alt')");
    defer select.finalize();

    try select.bind_text(1, record);
    try select.bind_text(2, title_key);
    try select.bind_text(3, alt_key);

    const stepped = try select.step();

    std.debug.assert(stepped);

    return try select.read(Words, arena);
}

/// The files filed straight in a folder, not through one below it.
/// The first `limit` files filed in a folder.
pub fn filed_in(
    connection: *db.Db,
    arena: std.mem.Allocator,
    folder: []const u8,
    limit: u32,
) db.Error![]const []const u8 {
    std.debug.assert(folder.len > 0);
    std.debug.assert(folder.len <= 128 and limit > 0);

    var select = try connection.prepare(
        "SELECT t.record FROM record_terms t JOIN media m ON m.record = t.record " ++
            "WHERE t.term = ?1 AND t.slot = 'live' AND t.field = 'media_folders' " ++
            "AND t.explicit = 1 ORDER BY t.record LIMIT ?2",
    );
    defer select.finalize();

    try select.bind_text(1, folder);
    try select.bind_int(2, limit);

    var found: std.ArrayList([]const u8) = .empty;

    while (try select.step()) {
        std.debug.assert(found.items.len < limit);

        const row = try select.read(struct {
            record: []const u8,
        }, arena);

        try found.append(arena, row.record);
    }

    return found.items;
}

test "media rows: insert, read by record, key and hash, flip privacy, gone with the record" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;

    try list.seed_record(connection, "m1");

    const hash = &@as([64]u8, @splat('a'));

    try insert(connection, .{
        .record = "m1",
        .filename = "cat.jpg",
        .mime_type = "image/jpeg",
        .size = 4,
        .width = 2,
        .height = 1,
        .storage_key = "2026/10/cat-abc123.jpg",
        .hash = hash,
        .private = false,
        .created_at = 1,
    });

    const found = (try get(connection, arena, "m1")).?;

    try std.testing.expectEqualStrings("cat.jpg", found.filename);
    try std.testing.expectEqual(@as(?i64, 2), found.width);
    try std.testing.expect((try by_key(connection, arena, "2026/10/cat-abc123.jpg")) != null);
    try std.testing.expect((try by_key(connection, arena, "2026/10/dog.jpg")) == null);
    try std.testing.expectEqualStrings("m1", (try by_hash(connection, arena, hash)).?.record);
    try set_private(connection, "m1", true);
    try std.testing.expect((try get(connection, arena, "m1")).?.private);
    try set_missing(connection, "m1", true);
    try std.testing.expect((try kept_after(connection, arena, "", 10))[0].missing);
    try std.testing.expectEqual(@as(usize, 0), (try kept_after(connection, arena, "m1", 10)).len);
    try connection.exec("UPDATE media SET unreviewed = 1");
    try reviewed(connection, &.{"m1"});
    try std.testing.expect(!(try get(connection, arena, "m1")).?.unreviewed);
    try connection.exec("DELETE FROM records WHERE id = 'm1'");
    try std.testing.expect((try get(connection, arena, "m1")) == null);
}

test "a Pending file stays pending until its facts are filled in" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const connection = &fixture.connection;

    try list.seed_record(connection, "m1");
    try insert(connection, .{
        .record = "m1",
        .filename = "cat.jpg",
        .mime_type = "image/jpeg",
        .size = 0,
        .width = null,
        .height = null,
        .storage_key = "2026/10/cat-abc123.jpg",
        .hash = "",
        .private = false,
        .created_at = 1,
        .pending = true,
    });

    try std.testing.expect((try get(connection, arena, "m1")).?.pending);

    try filled(connection, "m1", .{
        .size = 4,
        .width = 2,
        .height = 1,
        .hash = &@as([64]u8, @splat('a')),
    });

    const came = (try get(connection, arena, "m1")).?;

    try std.testing.expect(!came.pending);
    try std.testing.expectEqual(@as(i64, 4), came.size);
}
