//! Approvals: the plugin requests a device asked for that wait for its person
//! (`operations/approval.zig`). One waiting approval per device and agent session at a time;
//! what it asks next joins it.
const std = @import("std");
const ids = @import("../lib/id.zig");
const next_id = @import("next_id.zig");
const db = @import("../lib/db.zig");

pub const id_len = ids.len;
/// Approvals answered at once, at most.
pub const approvals_max: u32 = 50;
/// Requests one approval holds, at most.
pub const items_max: u32 = 64;

/// One row of `approvals`. Field order is the column order of `select_approval`.
pub const Approval = struct {
    id: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    device_name: []const u8,
    conversation_id: []const u8,
    state: []const u8,
    created_at: i64,
    decided_by: []const u8,
    decided_at: i64,
    /// The agent session it was asked in; empty for none.
    session_id: []const u8,
};

const select_approval = "SELECT id, user_id, device_id, device_name, conversation_id, " ++
    "state, created_at, decided_by, decided_at, session_id FROM approvals";

/// One row of `approval_items`. Field order is the column order of `select_item`.
pub const Item = struct {
    position: i64,
    plugin: []const u8,
    key: []const u8,
    sentence: []const u8,
    /// The `plugin.set_grant` input that grants it, as the device asked.
    input: []const u8,
    state: []const u8,
    message: []const u8,
    /// `low`, `medium` or `high`, as the plugin asked it.
    tier: []const u8,
};

const select_item = "SELECT position, plugin, key, sentence, input, state, message, tier " ++
    "FROM approval_items";

pub const New = struct {
    user_id: []const u8,
    device_id: []const u8,
    device_name: []const u8,
    conversation_id: []const u8 = "",
    session_id: []const u8 = "",
};

/// The approval still waiting that the device asked in this session, else a new one.
pub fn open_for(
    connection: *db.Db,
    io: std.Io,
    arena: std.mem.Allocator,
    new: New,
    now_ms: i64,
) db.Error![]const u8 {
    std.debug.assert(new.user_id.len > 0);
    std.debug.assert(new.device_id.len > 0);

    var select = try connection.prepare(
        "SELECT id FROM approvals WHERE device_id = ?1 AND session_id = ?2 " ++
            "AND state = 'waiting' ORDER BY created_at DESC LIMIT 1",
    );
    defer select.finalize();

    try select.bind_text(1, new.device_id);
    try select.bind_text(2, new.session_id);

    if (try select.step()) {
        const Row = struct {
            id: []const u8,
        };

        return (try select.read(Row, arena)).id;
    }

    var id_buffer: [id_len]u8 = undefined;
    const made = try next_id.next("approvals", connection, io, now_ms, &id_buffer);
    const id = arena.dupe(u8, made) catch return error.OutOfMemory;
    var insert = try connection.prepare(
        "INSERT INTO approvals (id, user_id, device_id, device_name, conversation_id, state, " ++
            "created_at, decided_by, decided_at, session_id) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, 'waiting', ?6, '', 0, ?7)",
    );
    defer insert.finalize();

    try insert.bind_text(1, id);
    try insert.bind_text(2, new.user_id);
    try insert.bind_text(3, new.device_id);
    try insert.bind_text(4, new.device_name);
    try insert.bind_text(5, new.conversation_id);
    try insert.bind_int(6, now_ms);
    try insert.bind_text(7, new.session_id);
    try insert.exec();

    return id;
}

pub const NewItem = struct {
    plugin: []const u8,
    key: []const u8,
    sentence: []const u8,
    input: []const u8,
    tier: []const u8 = "high",
};

/// Adds a request after the approval's last, or replaces the one it holds for the same
/// plugin and key (what it asks for now wins). Null once the approval is full.
pub fn add(connection: *db.Db, approval_id: []const u8, item: NewItem) db.Error!?u32 {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(item.plugin.len > 0 and item.key.len > 0);

    var update = try connection.prepare(
        "UPDATE approval_items SET input = ?4, sentence = ?5, tier = ?6 WHERE approval_id = ?1 " ++
            "AND plugin = ?2 AND key = ?3 RETURNING position",
    );
    defer update.finalize();

    try update.bind_text(1, approval_id);
    try update.bind_text(2, item.plugin);
    try update.bind_text(3, item.key);
    try update.bind_text(4, item.input);
    try update.bind_text(5, item.sentence);
    try update.bind_text(6, item.tier);

    if (try update.step()) {
        return @intCast(update.read_int());
    }

    const count = try count_of(connection, approval_id);

    if (count >= items_max) {
        return null;
    }

    var insert = try connection.prepare(
        "INSERT INTO approval_items (approval_id, position, plugin, key, sentence, input, " ++
            "state, message, tier) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'waiting', '', ?7)",
    );
    defer insert.finalize();

    try insert.bind_text(1, approval_id);
    try insert.bind_int(2, count + 1);
    try insert.bind_text(3, item.plugin);
    try insert.bind_text(4, item.key);
    try insert.bind_text(5, item.sentence);
    try insert.bind_text(6, item.input);
    try insert.bind_text(7, item.tier);
    try insert.exec();

    return count + 1;
}

fn count_of(connection: *db.Db, approval_id: []const u8) db.Error!u32 {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(items_max > 0);

    var select = try connection.prepare(
        "SELECT count(*) FROM approval_items WHERE approval_id = ?1",
    );
    defer select.finalize();

    try select.bind_text(1, approval_id);
    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

/// The waiting approval the device asked in the session (empty: in none), if any.
pub fn waiting_of_device(
    connection: *db.Db,
    arena: std.mem.Allocator,
    device_id: []const u8,
    session_id: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(device_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT id FROM approvals WHERE device_id = ?1 " ++
        "AND session_id = ?2 AND state = 'waiting' ORDER BY created_at DESC LIMIT 1");
    defer select.finalize();

    try select.bind_text(1, device_id);
    try select.bind_text(2, session_id);

    if (!try select.step()) {
        return null;
    }

    const Row = struct {
        id: []const u8,
    };

    return (try select.read(Row, arena)).id;
}

/// The waiting approval the device asked in the session asking something for this plugin, if
/// any.
pub fn waiting_for(
    connection: *db.Db,
    arena: std.mem.Allocator,
    device_id: []const u8,
    session_id: []const u8,
    plugin: []const u8,
) db.Error!?[]const u8 {
    std.debug.assert(device_id.len > 0);
    std.debug.assert(plugin.len > 0);

    var select = try connection.prepare("SELECT a.id FROM approvals a JOIN approval_items i " ++
        "ON i.approval_id = a.id WHERE a.device_id = ?1 AND a.session_id = ?3 " ++
        "AND a.state = 'waiting' AND i.plugin = ?2 AND i.state = 'waiting' LIMIT 1");
    defer select.finalize();

    try select.bind_text(1, device_id);
    try select.bind_text(2, plugin);
    try select.bind_text(3, session_id);

    if (!try select.step()) {
        return null;
    }

    const Row = struct {
        id: []const u8,
    };

    return (try select.read(Row, arena)).id;
}

pub fn get(connection: *db.Db, arena: std.mem.Allocator, id: []const u8) db.Error!?Approval {
    std.debug.assert(connection.transaction_depth <= 8);

    // A caller's text: no row is kept under an empty key.
    if (id.len == 0) {
        return null;
    }

    var select = try connection.prepare(select_approval ++ " WHERE id = ?1");
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Approval, arena);
}

pub fn list_by_user(
    connection: *db.Db,
    arena: std.mem.Allocator,
    user_id: []const u8,
    waiting_only: bool,
    offset: u32,
    limit: u32,
) db.Error![]Approval {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(limit > 0 and limit <= approvals_max);

    var select = try connection.prepare(select_approval ++
        " WHERE user_id = ?1 AND (?2 = 0 OR state = 'waiting') " ++
        "ORDER BY created_at DESC, id DESC LIMIT ?3 OFFSET ?4");
    defer select.finalize();

    try select.bind_text(1, user_id);
    try select.bind_int(2, @intFromBool(waiting_only));
    try select.bind_int(3, limit);
    try select.bind_int(4, offset);

    var rows: std.ArrayList(Approval) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Approval, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

pub fn count_by_user(connection: *db.Db, user_id: []const u8, waiting_only: bool) db.Error!u32 {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT count(*) FROM approvals WHERE user_id = ?1 " ++
        "AND (?2 = 0 OR state = 'waiting')");
    defer select.finalize();

    try select.bind_text(1, user_id);
    try select.bind_int(2, @intFromBool(waiting_only));
    std.debug.assert(try select.step());

    return @intCast(select.read_int());
}

pub fn items(
    connection: *db.Db,
    arena: std.mem.Allocator,
    approval_id: []const u8,
) db.Error![]Item {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(items_max > 0);

    var select = try connection.prepare(select_item ++ " WHERE approval_id = ?1 ORDER BY position");
    defer select.finalize();

    try select.bind_text(1, approval_id);

    var rows: std.ArrayList(Item) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Item, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}

pub const ItemState = enum { waiting, granted, refused, failed, taken_back };

pub fn settle(
    connection: *db.Db,
    approval_id: []const u8,
    position: u32,
    state: ItemState,
    message: []const u8,
) db.Error!void {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(position > 0);

    var update = try connection.prepare("UPDATE approval_items SET state = ?3, message = ?4 " ++
        "WHERE approval_id = ?1 AND position = ?2");
    defer update.finalize();

    try update.bind_text(1, approval_id);
    try update.bind_int(2, position);
    try update.bind_text(3, @tagName(state));
    try update.bind_text(4, message);
    try update.exec();
}

/// The approval taken back: what it granted is revoked; `taken_back`, by whom and when.
pub fn take_back(
    connection: *db.Db,
    approval_id: []const u8,
    by: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(by.len > 0);

    var update = try connection.prepare("UPDATE approvals SET state = 'taken_back', " ++
        "decided_by = ?2, decided_at = ?3 WHERE id = ?1");
    defer update.finalize();

    try update.bind_text(1, approval_id);
    try update.bind_text(2, by);
    try update.bind_int(3, now_ms);
    try update.exec();
}

/// A grant made through an approval: the device it was asked for, who approved it, when.
pub const Granted = struct {
    device_name: []const u8,
    decided_by: []const u8,
    decided_at: i64,
};

/// The latest approval that granted the plugin `key` and still stands; null when none did.
pub fn granted_by(
    connection: *db.Db,
    arena: std.mem.Allocator,
    plugin: []const u8,
    key: []const u8,
) db.Error!?Granted {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(key.len > 0);

    var select = try connection.prepare("SELECT a.device_name, a.decided_by, a.decided_at " ++
        "FROM approval_items i JOIN approvals a ON a.id = i.approval_id " ++
        "WHERE i.plugin = ?1 AND i.key = ?2 AND i.state = 'granted' AND a.state = 'approved' " ++
        "ORDER BY a.decided_at DESC LIMIT 1");
    defer select.finalize();

    try select.bind_text(1, plugin);
    try select.bind_text(2, key);

    if (!try select.step()) {
        return null;
    }

    return try select.read(Granted, arena);
}

/// The approval decided: `approved` or `refused`, by whom and when.
pub fn decide(
    connection: *db.Db,
    approval_id: []const u8,
    approved: bool,
    by: []const u8,
    now_ms: i64,
) db.Error!void {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(by.len > 0);

    var update = try connection.prepare("UPDATE approvals SET state = ?2, decided_by = ?3, " ++
        "decided_at = ?4 WHERE id = ?1");
    defer update.finalize();

    try update.bind_text(1, approval_id);
    try update.bind_text(2, if (approved) "approved" else "refused");
    try update.bind_text(3, by);
    try update.bind_int(4, now_ms);
    try update.exec();
}

/// What one agent session asked its person: the plugins, and when it last asked.
pub const Asked = struct {
    session_id: []const u8,
    /// The plugins, comma-separated.
    plugins: []const u8,
    last_at: i64,
};

/// What each of the person's agent sessions asked, in one read.
pub fn asked_by_sessions(
    connection: *db.Db,
    arena: std.mem.Allocator,
    user_id: []const u8,
) db.Error![]Asked {
    std.debug.assert(user_id.len > 0);
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT a.session_id, group_concat(DISTINCT i.plugin), " ++
        "max(a.created_at) FROM approvals a JOIN approval_items i ON i.approval_id = a.id " ++
        "WHERE a.user_id = ?1 AND a.session_id != '' GROUP BY a.session_id LIMIT 1000");
    defer select.finalize();

    try select.bind_text(1, user_id);

    var rows: std.ArrayList(Asked) = .empty;

    while (try select.step()) {
        rows.append(arena, try select.read(Asked, arena)) catch return error.OutOfMemory;
    }

    return rows.items;
}
