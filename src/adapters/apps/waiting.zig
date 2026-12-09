//! The pages waiting to be built again in the background, shared by `serve`, which drops
//! them, and the builder beside it (`publr pages-run`), which writes them. `serve` raises the
//! generation before it drops a page's file and, when it dropped one, says pages wait and
//! why. The builder writes a page only while the generation it read before drawing the page
//! still holds, so a page a change dropped meanwhile is never written from older content,
//! and after a pass says up to which generation the folder is whole.
const std = @import("std");
const store = @import("../../store.zig");
const db = @import("../../lib/db.zig");

const generation_key = "pages.generation";
const waiting_key = "pages.waiting";
const filled_key = "pages.filled";
const cause_key = "pages.cause";

/// The longest cause kept: what a run of background work says started it.
pub const cause_len_max: u32 = 200;

/// The generation now: raised before every drop.
pub fn generation(connection: *db.Db) u64 {
    std.debug.assert(generation_key.len > 0);

    return number(connection, generation_key);
}

/// Raised before a page's file is dropped: a page the builder is drawing now is not written.
/// A failure is said by the caller, who drops nothing then.
pub fn raise(connection: *db.Db, now_ms: i64) db.Error!u64 {
    std.debug.assert(now_ms >= 0);

    const next = generation(connection) + 1;

    try set_number(connection, generation_key, next, now_ms);

    return next;
}

/// Pages were dropped, because of `cause`: the builder has work up to the generation now.
pub fn dropped(connection: *db.Db, cause: []const u8, now_ms: i64) db.Error!void {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(cause.len > 0);

    const words = cause[0..@min(cause.len, cause_len_max)];

    try store.settings.set(connection, cause_key, words, now_ms);
    try set_number(connection, waiting_key, generation(connection), now_ms);
}

/// Whether a drop came after the last pass that left the folder whole.
pub fn waits(connection: *db.Db) bool {
    std.debug.assert(waiting_key.len > 0);

    return number(connection, waiting_key) > number(connection, filled_key);
}

/// A pass that began at generation `upto` wrote every page it found missing.
pub fn filled(connection: *db.Db, upto: u64, now_ms: i64) db.Error!void {
    std.debug.assert(now_ms >= 0);

    if (upto > number(connection, filled_key)) {
        try set_number(connection, filled_key, upto, now_ms);
    }
}

/// What dropped the pages last, as people read it; empty when nothing said.
pub fn cause_said(connection: *db.Db, arena: std.mem.Allocator) []const u8 {
    std.debug.assert(cause_key.len > 0);

    // Dropped error: a cause that cannot be read leaves the run without one.
    return (store.settings.get(connection, arena, cause_key) catch null) orelse "";
}

/// A key's number; 0 when unset or unreadable, which reads as nothing waiting.
fn number(connection: *db.Db, key: []const u8) u64 {
    std.debug.assert(key.len > 0);

    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    // Dropped error: unreadable reads as 0; the next drop sets it again.
    const text = (store.settings.get(connection, fixed.allocator(), key) catch null) orelse "0";

    // Dropped error: a value that is not a number reads as 0.
    return std.fmt.parseInt(u64, text, 10) catch 0;
}

fn set_number(connection: *db.Db, key: []const u8, value: u64, now_ms: i64) db.Error!void {
    std.debug.assert(key.len > 0);
    std.debug.assert(now_ms >= 0);

    var buffer: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;

    try store.settings.set(connection, key, text, now_ms);
}

/// What a batch of changed keys did, as people read it: the most telling key wins.
pub fn cause_of(keys: []const []const u8) []const u8 {
    std.debug.assert(keys.len <= 1 << 20);

    const said = [_]struct {
        prefix: []const u8,
        words: []const u8,
    }{
        .{
            .prefix = "site_scripts",
            .words = "Scripts on pages turned on or off",
        },
        .{
            .prefix = "providers:",
            .words = "A provider changed",
        },
        .{
            .prefix = "type:",
            .words = "Content published",
        },
        .{
            .prefix = "record:",
            .words = "Content published",
        },
        .{
            .prefix = "taxonomy:",
            .words = "Terms changed",
        },
        .{
            .prefix = "term:",
            .words = "Terms changed",
        },
        .{
            .prefix = "mod:",
            .words = "A mod changed",
        },
        .{
            .prefix = "internal:",
            .words = "Plugin data changed",
        },
    };

    for (said) |entry| {
        for (keys) |key| {
            if (std.mem.startsWith(u8, key, entry.prefix)) {
                return entry.words;
            }
        }
    }

    return "Site data changed";
}

test "a drop after a pass's start leaves work; a pass from the drop's generation clears it" {
    var harness: @import("../../sdk.zig").testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const connection = &harness.fixture.connection;

    try std.testing.expect(!waits(connection));

    const started = generation(connection);
    const raised = try raise(connection, 1);

    try std.testing.expect(raised == started + 1);
    try dropped(connection, "Content published", 1);
    try std.testing.expect(waits(connection));
    try filled(connection, started, 2);
    try std.testing.expect(waits(connection));
    try filled(connection, raised, 3);
    try std.testing.expect(!waits(connection));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const said = cause_said(connection, arena_state.allocator());

    try std.testing.expectEqualStrings("Content published", said);
    try std.testing.expectEqualStrings("Terms changed", cause_of(&.{ "term:1", "all_records" }));
}
