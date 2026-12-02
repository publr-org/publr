//! What an `.ephemeral` job answers someone waiting for it (a template's `call` in a dynamic
//! island): the ticket naming one wait, and the change a following island hears.
const std = @import("std");

/// The change key an answer marks when it arrives: `answer:<ticket>`, read by the island
/// waiting for it.
pub const key_prefix = "answer:";
/// A ticket's length: hex of a 128-bit hash.
pub const ticket_len: u32 = 32;
/// How fast an `.ephemeral` job tries again: a second, doubling, within its time.
pub const backoff_ms_min: i64 = 1000;

pub const State = enum { pending, answered, failed };

/// One wait: the same app, visitor, page view, job and input find the same ticket, so the
/// island drawn again in that view never queues the job twice; a reload is a new view.
pub fn ticket_of(
    out: *[ticket_len]u8,
    app: []const u8,
    visitor: []const u8,
    view: []const u8,
    job: []const u8,
    input: []const u8,
) []const u8 {
    std.debug.assert(job.len > 0);
    std.debug.assert(input.len > 0);

    var hash = std.crypto.hash.Blake3.init(.{});

    for ([_][]const u8{ app, visitor, view, job, input }) |part| {
        var length: [8]u8 = undefined;

        std.mem.writeInt(u64, &length, part.len, .little);
        hash.update(&length);
        hash.update(part);
    }

    var digest: [ticket_len / 2]u8 = undefined;

    hash.final(&digest);

    out.* = std.fmt.bytesToHex(digest, .lower);

    return out;
}

/// How long an `.ephemeral` job waits after `attempts` failed runs.
pub fn backoff_ms(attempts: u32) i64 {
    std.debug.assert(attempts < 64);

    return backoff_ms_min << @intCast(@min(attempts, 10));
}

test "one wait, one ticket; another visitor or view, another" {
    const input = "{\"cart\":\"c1\"}";
    var first_buffer: [ticket_len]u8 = undefined;
    var again_buffer: [ticket_len]u8 = undefined;
    var other_buffer: [ticket_len]u8 = undefined;
    var reload_buffer: [ticket_len]u8 = undefined;

    const first = ticket_of(&first_buffer, "www", "v1", "p1", "courier.rates", input);
    const again = ticket_of(&again_buffer, "www", "v1", "p1", "courier.rates", input);
    const other = ticket_of(&other_buffer, "www", "v2", "p1", "courier.rates", input);
    const reload = ticket_of(&reload_buffer, "www", "v1", "p2", "courier.rates", input);

    try std.testing.expectEqualStrings(first, again);
    try std.testing.expect(!std.mem.eql(u8, first, other));
    try std.testing.expect(!std.mem.eql(u8, first, reload));
    try std.testing.expectEqual(@as(i64, 4000), backoff_ms(2));
}
