//! The memory stb works in. A large block (a picture's pixels, its compressed data) is taken
//! from the system and given back to it as soon as it is freed: through libc's malloc a
//! large picture's hundreds of MB stayed with the process long after the copy was made.
//! Small ones stay with libc's malloc, which reuses them: the PNG writer takes thousands,
//! and a system call for each made a copy half as slow again. Each block carries its size
//! in front of it, which tells `free` and `realloc` where it came from. The browser build
//! keeps libc's for all (`stb_impl.c` in `build/vendors.zig`).

const std = @import("std");

/// `size_t`, as the C side passes it.
const Bytes = usize;

const pages = std.heap.page_allocator;
const alignment: std.mem.Alignment = .@"16";
const header_bytes: u32 = 16;
/// From this size on, a block is the system's own.
const large_bytes: u32 = 256 << 10;

comptime {
    std.debug.assert(header_bytes >= @sizeOf(Bytes));
    std.debug.assert(header_bytes == alignment.toByteUnits());
    std.debug.assert(large_bytes % std.heap.page_size_max == 0);
}

export fn publr_image_malloc(size: Bytes) ?*anyopaque {
    // Dropped error: C is told of no memory by a null pointer; stb then fails "outofmem",
    // which `Pixels.decode` gives back as OutOfMemory.
    const total = std.math.add(Bytes, header_bytes, size) catch return null;
    const start: [*]align(16) u8 = if (total >= large_bytes)
        // Dropped error: as above, a null pointer.
        (pages.alignedAlloc(u8, alignment, total) catch return null).ptr
    else
        @ptrCast(@alignCast(std.c.malloc(total) orelse return null));

    std.mem.writeInt(Bytes, start[0..@sizeOf(Bytes)], size, .little);

    std.debug.assert(size_of(start) == size);

    return start + header_bytes;
}

export fn publr_image_free(pointer: ?*anyopaque) void {
    const given = pointer orelse return;
    const start = start_of(given);
    const total = header_bytes + size_of(start);

    std.debug.assert(total >= header_bytes);

    if (total >= large_bytes) {
        pages.free(start[0..total]);
    } else {
        std.c.free(start);
    }
}

export fn publr_image_realloc(pointer: ?*anyopaque, size: Bytes) ?*anyopaque {
    const given = pointer orelse return publr_image_malloc(size);
    const start = start_of(given);
    const kept = @min(size_of(start), size);
    const total_before = header_bytes + size_of(start);
    // Dropped error: a size past the address space is no memory, a null pointer to C.
    const total = std.math.add(Bytes, header_bytes, size) catch return null;

    std.debug.assert(total_before >= header_bytes);

    // Large before and after: the pages are grown or cut where the system can.
    if (total_before >= large_bytes and total >= large_bytes) {
        if (pages.remap(start[0..total_before], total)) |moved| {
            std.mem.writeInt(Bytes, moved[0..@sizeOf(Bytes)], size, .little);
            return moved.ptr + header_bytes;
        }
    }

    const fresh = publr_image_malloc(size) orelse return null;
    const into: [*]u8 = @ptrCast(fresh);

    @memcpy(into[0..kept], start[header_bytes..][0..kept]);
    publr_image_free(given);

    return fresh;
}

fn start_of(pointer: *anyopaque) [*]align(16) u8 {
    const bytes: [*]u8 = @ptrCast(pointer);
    const start: [*]align(16) u8 = @alignCast(bytes - header_bytes);

    std.debug.assert(size_of(start) < std.math.maxInt(Bytes));

    return start;
}

fn size_of(start: [*]align(16) const u8) Bytes {
    const size = std.mem.readInt(Bytes, start[0..@sizeOf(Bytes)], .little);

    std.debug.assert(size <= std.math.maxInt(Bytes) - @as(Bytes, header_bytes));

    return size;
}

test "blocks keep their bytes, from small to large and back, and go back" {
    const first: [*]u8 = @ptrCast(publr_image_malloc(100).?);

    @memset(first[0..100], 7);

    const grown: [*]u8 = @ptrCast(publr_image_realloc(first, 1 << 20).?);

    try std.testing.expectEqual(@as(u8, 7), grown[99]);

    const larger: [*]u8 = @ptrCast(publr_image_realloc(grown, 3 << 20).?);

    try std.testing.expectEqual(@as(u8, 7), larger[0]);

    const shrunk: [*]u8 = @ptrCast(publr_image_realloc(larger, 10).?);

    try std.testing.expectEqual(@as(u8, 7), shrunk[9]);
    publr_image_free(shrunk);
    publr_image_free(null);
}
