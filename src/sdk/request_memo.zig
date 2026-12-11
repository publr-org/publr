//! A value worked out once per request and handed back after (what the site's statuses are,
//! a setting decoded), kept beside the request's definitions (`definition_cache.zig`) and
//! forgotten with them on every write. Outside a request it is worked out every time.
const std = @import("std");
const Ctx = @import("context.zig").Ctx;
const Error = @import("operation.zig").Error;

/// `make(ctx, args...)`, the first time in a request; after, what it answered then. `key`
/// names the value with whatever its arguments are.
pub fn remembered(
    comptime Kept: type,
    ctx: *Ctx,
    key: []const u8,
    comptime make: anytype,
    args: anytype,
) Error!Kept {
    std.debug.assert(key.len > 0);

    const cache = ctx.definitions orelse return @call(.auto, make, .{ctx} ++ args);
    const arena = cache.arena_for(ctx.arena, ctx.scratch_set_aside) orelse
        cache.arena_for(ctx.arena, ctx.calls_set_aside) orelse
        return @call(.auto, make, .{ctx} ++ args);

    if (cache.get(key)) |kept| {
        const found: *const Kept = @ptrCast(@alignCast(kept));

        return found.*;
    }

    // Worked out in the request's arena, so a read on the scratch keeps it too.
    var reading = ctx.*;

    reading.arena = arena;
    defer ctx.next_operation_id = reading.next_operation_id;

    const made = try @call(.auto, make, .{&reading} ++ args);
    const kept = arena.create(Kept) catch return error.OutOfMemory;

    kept.* = made;
    cache.put(key, @ptrCast(kept));

    return made;
}
