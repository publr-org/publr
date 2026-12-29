//! The first paths in byte order past a mark, out of a walk that meets them in any order:
//! what one bounded step of a long walk takes. The next step starts past the last path the
//! step took, so every path is taken once, whatever the walk's order.
const std = @import("std");

/// The most paths any batch keeps; each keeps up to its own `limit`.
pub const paths_max: u32 = 200;
pub const path_len_max: u32 = 512;

pub const PathBatch = struct {
    /// Only paths after this one, in byte order, are offered a place.
    after: []const u8,
    /// The most paths this batch keeps.
    limit: u32 = paths_max,
    paths: [paths_max][path_len_max]u8 = undefined,
    lens: [paths_max]u16 = undefined,
    sizes: [paths_max]u64 = undefined,
    /// The slots in path order.
    order: [paths_max]u8 = undefined,
    len: u32 = 0,
    /// Paths past `after` offered, kept or not.
    offered: u32 = 0,

    /// Keeps the path when it is among the first `limit` past `after`.
    pub fn offer(batch: *PathBatch, path: []const u8, size: u64) void {
        std.debug.assert(path.len > 0 and path.len <= path_len_max);
        std.debug.assert(batch.len <= batch.limit and batch.limit <= paths_max);

        if (std.mem.order(u8, path, batch.after) != .gt) {
            return;
        }

        batch.offered += 1;

        var slot: u8 = @intCast(batch.len);

        if (batch.len == batch.limit) {
            const last = batch.order[batch.limit - 1];

            if (std.mem.order(u8, path, batch.path_in(last)) != .lt) {
                return;
            }

            slot = last;
            batch.len -= 1;
        }

        const at = batch.place_of(path);

        std.mem.copyBackwards(
            u8,
            batch.order[at + 1 .. batch.len + 1],
            batch.order[at..batch.len],
        );
        batch.order[at] = slot;
        @memcpy(batch.paths[slot][0..path.len], path);
        batch.lens[slot] = @intCast(path.len);
        batch.sizes[slot] = size;
        batch.len += 1;

        std.debug.assert(batch.len <= batch.limit);
    }

    /// The `index`th path in byte order.
    pub fn path_at(batch: *const PathBatch, index: u32) []const u8 {
        std.debug.assert(index < batch.len);

        return batch.path_in(batch.order[index]);
    }

    pub fn size_at(batch: *const PathBatch, index: u32) u64 {
        std.debug.assert(index < batch.len);

        return batch.sizes[batch.order[index]];
    }

    fn path_in(batch: *const PathBatch, slot: u8) []const u8 {
        std.debug.assert(slot < paths_max);

        return batch.paths[slot][0..batch.lens[slot]];
    }

    /// Where `path` goes among the kept ones: before the first one after it.
    fn place_of(batch: *const PathBatch, path: []const u8) u32 {
        std.debug.assert(batch.len < batch.limit);

        var low: u32 = 0;
        var high: u32 = batch.len;

        while (low < high) {
            const middle = low + (high - low) / 2;

            if (std.mem.order(u8, batch.path_at(middle), path) == .lt) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }

        std.debug.assert(low <= batch.len);

        return low;
    }
};

test "a batch keeps the first paths past its mark, whatever order they come in" {
    const batch = try std.testing.allocator.create(PathBatch);
    defer std.testing.allocator.destroy(batch);

    batch.* = .{
        .after = "b/010.jpg",
        .limit = 100,
    };

    var name_buffer: [32]u8 = undefined;
    var number: u32 = 250;

    // Offered from the last to the first, so every new one displaces the batch's last.
    while (number > 0) : (number -= 1) {
        const name = try std.fmt.bufPrint(&name_buffer, "b/{d:0>3}.jpg", .{number});

        batch.offer(name, number);
    }

    batch.offer("a/first.jpg", 1);

    try std.testing.expectEqual(@as(u32, 100), batch.len);
    try std.testing.expectEqual(@as(u32, 240), batch.offered);
    try std.testing.expectEqualStrings("b/011.jpg", batch.path_at(0));
    try std.testing.expectEqualStrings("b/110.jpg", batch.path_at(99));
    try std.testing.expectEqual(@as(u64, 11), batch.size_at(0));

    const empty: PathBatch = .{
        .after = "",
    };

    try std.testing.expectEqual(@as(u32, 0), empty.len);
}
