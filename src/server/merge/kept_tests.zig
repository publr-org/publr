//! Whose work a unit in a branch is (`kept.zig`), read from activity on fixtures: what a
//! device may remove for good itself (`removal.own_work`) and reset itself (`merge.reset`),
//! and every case that refuses it.
const std = @import("std");
const db = @import("../../lib/db.zig");
const publr = @import("../../publr/root.zig");
const kept = @import("kept.zig");

const Database = publr.Host.Database;

const device = "token:dev_1";
const other_device = "token:dev_2";

/// A write in the activity log: who, and the units it touched.
fn wrote(connection: *db.Db, actor: []const u8, units_json: []const u8) !void {
    std.debug.assert(actor.len > 0);
    std.debug.assert(units_json.len > 1);

    var insert = try connection.prepare(
        "INSERT INTO activity (at, actor, app, operation, input, units, calls) " ++
            "VALUES (1, ?1, '', 'record.save', '{}', ?2, '[]')",
    );
    defer insert.finalize();

    try insert.bind_text(1, actor);
    try insert.bind_text(2, units_json);
    try insert.exec();
}

fn record_in(connection: *db.Db, id: []const u8) !void {
    std.debug.assert(id.len > 0);

    try connection.exec(
        "INSERT INTO content_types (id, handle, name, icon, public, system, editor, " ++
            "editor_config, definition, created_at, updated_at) VALUES ('ct_post', 'post', " ++
            "'Post', 'file', 1, 0, '', '{}', '{}', 1, 1)",
    );

    var insert = try connection.prepare(
        "INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at) " ++
            "VALUES (?1, 'ct_post', 'published', 0, 1, 1, 1)",
    );
    defer insert.finalize();

    try insert.bind_text(1, id);
    try insert.exec();
}

const Copies = struct {
    branch: db.testing.Fixture = undefined,
    base: db.testing.Fixture = undefined,

    fn init(copies: *Copies) !void {
        std.debug.assert(db.schema.tables.len > 0);

        try copies.branch.init();
        errdefer copies.branch.deinit();
        try copies.base.init();

        // Before the branch was made: one write, in both (the branch is a copy of the base).
        for ([_]*db.Db{ &copies.branch.connection, &copies.base.connection }) |connection| {
            try wrote(connection, "u_admin", "[\"record:old\"]");
        }
    }

    fn deinit(copies: *Copies) void {
        copies.base.deinit();
        copies.branch.deinit();
    }

    fn of(fixture: *db.testing.Fixture) Database {
        return .{
            .connection = &fixture.connection,
        };
    }
};

/// Whether `device` may treat a unit as its own work: made here, or changed only by it.
const Ask = struct {
    branch: Database,
    base: Database,
    arena: std.mem.Allocator,
    start: i64,

    fn made(ask: Ask, unit: []const u8) !bool {
        return kept.made_here_by(ask.branch, ask.base, ask.arena, ask.start, unit, device);
    }

    fn changed(ask: Ask, unit: []const u8) !bool {
        return kept.changed_only_by(ask.branch, ask.arena, ask.start, unit, device);
    }
};

test "a record a device made in the branch, written by nobody else, is its own work" {
    var copies: Copies = .{};
    try copies.init();
    defer copies.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const branch = Copies.of(&copies.branch);
    const base = Copies.of(&copies.base);
    const start = try kept.start_of(base);
    const ask: Ask = .{
        .branch = branch,
        .base = base,
        .arena = arena,
        .start = start,
    };

    try std.testing.expectEqual(@as(i64, 1), start);

    try wrote(&copies.branch.connection, device, "[\"record:mine\"]");
    // Queued work, visitors and the system do not count as someone else.
    try wrote(&copies.branch.connection, "job:publr.media_sync", "[\"record:mine\"]");
    try wrote(&copies.branch.connection, "visitor:v1", "[\"record:mine\"]");
    try wrote(&copies.branch.connection, "system", "[\"record:mine\"]");

    try std.testing.expect(try ask.made("record:mine"));
    try std.testing.expect(try ask.changed("record:mine"));
}

test "own work refused: another wrote it, another made it, the base has it, made before" {
    var copies: Copies = .{};
    try copies.init();
    defer copies.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const branch = Copies.of(&copies.branch);
    const base = Copies.of(&copies.base);
    const start = try kept.start_of(base);
    const ask: Ask = .{
        .branch = branch,
        .base = base,
        .arena = arena,
        .start = start,
    };

    // Made by the device, then a person wrote it: it goes to the person.
    try wrote(&copies.branch.connection, device, "[\"record:edited\"]");
    try wrote(&copies.branch.connection, "u_editor", "[\"record:edited\"]");
    try std.testing.expect(!try ask.made("record:edited"));
    try std.testing.expect(!try ask.changed("record:edited"));

    // Made by another device.
    try wrote(&copies.branch.connection, other_device, "[\"record:theirs\"]");
    try wrote(&copies.branch.connection, device, "[\"record:theirs\"]");
    try std.testing.expect(!try ask.made("record:theirs"));
    try std.testing.expect(!try ask.changed("record:theirs"));

    // The base has it: never the device's to remove for good, though it alone changed it.
    try record_in(&copies.base.connection, "shared");
    try wrote(&copies.branch.connection, device, "[\"record:shared\"]");
    try std.testing.expect(!try ask.made("record:shared"));
    try std.testing.expect(try ask.changed("record:shared"));

    // Written before the branch was made: not made here.
    try std.testing.expect(!try ask.made("record:old"));
    // Never written since: nothing of the device's to reset.
    try std.testing.expect(!try ask.changed("record:old"));
    // Not a record.
    try std.testing.expect(!try ask.made("term:t1"));
}
