const std = @import("std");
const db = @import("../../lib/db.zig");
const definition_cache = @import("../definition_cache.zig");

const DefinitionCache = definition_cache.DefinitionCache;
const retired_max = definition_cache.retired_max;

/// What `find` does: the kept definition, else one decoded into the lasting memory and kept;
/// whether it was decoded.
fn found_or_decoded(cache: *DefinitionCache, key: []const u8) !bool {
    std.debug.assert(key.len > 0);

    if (cache.lasting_get(key) != null) {
        return false;
    }

    const memory = cache.lasting_memory() orelse return true;
    const decoded = try memory.dupe(u8, "a type, decoded, as large as a type is");

    cache.lasting_put(key, decoded.ptr);

    return true;
}

test "a schema change while a request runs leaves what it read in place until it ends" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var buffer: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var cache: DefinitionCache = .{};

    cache.keep(std.testing.allocator);
    defer cache.deinit();
    cache.lasting.db = &fixture.connection;

    cache.begin(fixed.allocator());
    try std.testing.expect(try found_or_decoded(&cache, "record:post"));

    const read: [*]const u8 = @ptrCast(cache.lasting_get("record:post").?);

    // A write changes the schema: what was kept no longer answers, and what was read stays
    // as it was until the request ends.
    try fixture.connection.exec("UPDATE schema_generation SET n = n + 1 WHERE id = 1");
    cache.forget();
    try std.testing.expectEqual(null, cache.lasting_get("record:post"));

    // The new generation is kept all the same: a thousand creates after it decode it once.
    var decoded: u32 = 0;

    for (0..1000) |_| {
        cache.forget();
        decoded += @intFromBool(try found_or_decoded(&cache, "record:post"));
    }

    try std.testing.expectEqual(@as(u32, 1), decoded);
    try std.testing.expectEqualStrings("a type, decoded", read[0..15]);
    try std.testing.expectEqual(@as(u32, 1), cache.lasting.retired_len);

    cache.end();

    // The request over, the old generation's memory is given back; the new one stays.
    try std.testing.expectEqual(@as(u32, 0), cache.lasting.retired_len);
    cache.begin(fixed.allocator());
    try std.testing.expect(!try found_or_decoded(&cache, "record:post"));
    cache.end();
}

test "a request through more schema changes than it can set aside keeps nothing more" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var buffer: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var cache: DefinitionCache = .{};

    cache.keep(std.testing.allocator);
    defer cache.deinit();
    cache.lasting.db = &fixture.connection;
    cache.begin(fixed.allocator());

    for (0..retired_max + 4) |_| {
        _ = try found_or_decoded(&cache, "record:post");
        try fixture.connection.exec("UPDATE schema_generation SET n = n + 1 WHERE id = 1");
        cache.forget();
    }

    // Bounded: at most `retired_max` generations held, then nothing more kept.
    try std.testing.expectEqual(retired_max, cache.lasting.retired_len);
    try std.testing.expect(cache.lasting.stale);
    try std.testing.expectEqual(null, cache.lasting_memory());

    cache.end();
    try std.testing.expect(!cache.lasting.stale);
    try std.testing.expectEqual(@as(u32, 0), cache.lasting.retired_len);
}
