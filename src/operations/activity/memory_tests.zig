//! A call that ran its memory out is in the error log all the same: its entry is written in
//! room of its own, never in the call's exhausted arena.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const activity = @import("../activity.zig");
const errors = @import("../errors.zig");

test "logs: a call whose memory ran out is in the error log, its input kept when short" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    var nothing: [1]u8 = undefined;
    var exhausted: std.heap.FixedBufferAllocator = .init(&nothing);
    var failing = harness.ctx(.system);

    failing.arena = exhausted.allocator();

    const synced: sdk.trail.Entry = .{
        .operation = "media.sync",
        .input = "{\"check\":false}",
        .secret = &.{},
        .calls = &.{ "record.create", "record.publish" },
        .events = &.{},
        .error_name = "OutOfMemory",
    };
    const created: sdk.trail.Entry = .{
        .operation = "record.create",
        .input = "{\"type\":\"note\",\"document\":{\"title\":\"Sealed, maybe\"}}",
        .secret = &.{},
        .calls = &.{},
        .events = &.{},
        .error_name = "OutOfMemory",
    };

    try std.testing.expect(activity.log.failure(&failing, &synced).?.entry > 0);
    try std.testing.expect(activity.log.failure(&failing, &created).?.entry > 0);
    try std.testing.expectEqual(@as(usize, 0), exhausted.end_index);

    const listed = try registry.SDK.dispatch(&system, errors.List, .{});

    try std.testing.expectEqual(@as(usize, 2), listed.entries.len);

    const sync_entry = listed.entries[1];
    const sync_input = try sync_entry.input.?.to_text(system.arena);

    try std.testing.expectEqualStrings("media.sync", sync_entry.operation);
    try std.testing.expectEqualStrings("OutOfMemory", sync_entry.@"error");
    try std.testing.expect(std.mem.indexOf(u8, sync_input, "check") != null);
    try std.testing.expectEqual(@as(usize, 2), sync_entry.calls.len);

    const record_input = try listed.entries[0].input.?.to_text(system.arena);

    try std.testing.expect(std.mem.indexOf(u8, record_input, "Sealed") == null);
    try std.testing.expect(std.mem.indexOf(u8, record_input, "not kept") != null);
}
