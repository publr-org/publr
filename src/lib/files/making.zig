//! Files being made on threads beside a running server, by name: what is asked for while
//! it is made is told so (and asked again), never made a second time, and a file that could
//! not be made says why once. Claimed and read on the server's thread only; a making thread
//! only says it is done.

const std = @import("std");

/// Files made at once, at most; past it a file is made where it is asked for.
pub const slots_max: u32 = 8;
pub const name_len_max: u32 = 512;

pub const Stage = enum(u8) { free, making, failed };

pub const Slot = struct {
    stage: std.atomic.Value(Stage) = .init(.free),
    name_buffer: [name_len_max]u8 = undefined,
    name_len: u32 = 0,
    /// Why it could not be made, when `failed`.
    failure: anyerror = error.Unexpected,

    pub fn name(slot: *const Slot) []const u8 {
        std.debug.assert(slot.name_len <= name_len_max);
        std.debug.assert(slot.stage.load(.acquire) != .free or slot.name_len == 0);

        return slot.name_buffer[0..slot.name_len];
    }

    /// From the making thread: made, or not and why.
    pub fn finish(slot: *Slot, outcome: anyerror!void) void {
        std.debug.assert(slot.stage.load(.acquire) == .making);
        std.debug.assert(slot.name_len > 0);

        if (outcome) |_| {
            slot.name_len = 0;
            slot.stage.store(.free, .release);
        } else |err| {
            slot.failure = err;
            slot.stage.store(.failed, .release);
        }
    }
};

pub const Claimed = union(enum) {
    /// Yours to make: start the thread, which calls `finish`.
    claimed: *Slot,
    /// Being made already.
    making,
    /// Made before and failed: why; asked again, it is made again.
    failed: anyerror,
    /// Every slot is taken: make it where it is asked for.
    full,
};

pub const Making = struct {
    /// Whether files are made on threads here: only a running server sets it; a command run
    /// on its own makes them where they are asked for.
    threads: bool = false,
    slots: [slots_max]Slot = @splat(.{}),

    pub fn claim(making: *Making, name: []const u8) Claimed {
        std.debug.assert(name.len > 0);
        std.debug.assert(making.threads);

        if (name.len > name_len_max) {
            return .full;
        }

        for (&making.slots) |*slot| {
            const stage = slot.stage.load(.acquire);

            if (stage != .free and std.mem.eql(u8, slot.name(), name)) {
                if (stage == .making) {
                    return .making;
                }

                const failure = slot.failure;

                slot.name_len = 0;
                slot.stage.store(.free, .release);

                return .{
                    .failed = failure,
                };
            }
        }

        // A failure nobody asked about again gives its slot up before a free one is short.
        const open = open_slot(making) orelse return .full;

        @memcpy(open.name_buffer[0..name.len], name);
        open.name_len = @intCast(name.len);
        open.stage.store(.making, .release);

        return .{
            .claimed = open,
        };
    }

    /// Gives a claimed slot back unmade: no thread could be started.
    pub fn give_back(making: *Making, slot: *Slot) void {
        std.debug.assert(slot.stage.load(.acquire) == .making);
        std.debug.assert(making.threads);

        slot.name_len = 0;
        slot.stage.store(.free, .release);
    }

    /// Waits for every making thread, up to `wait_max_ms`: the files are going.
    pub fn wait(making: *Making, io: std.Io) void {
        std.debug.assert(slots_max > 0);
        std.debug.assert(wait_max_ms > 0);

        var waited: u32 = 0;

        while (any_making(making) and waited < wait_max_ms) : (waited += 10) {
            // Dropped error: a sleep cut short only waits less.
            io.sleep(.fromMilliseconds(10), .awake) catch |err| {
                std.log.debug("making: waiting cut short: {t}", .{err});
            };
        }
    }
};

const wait_max_ms: u32 = 30_000;

fn open_slot(making: *Making) ?*Slot {
    std.debug.assert(making.slots.len == slots_max);
    std.debug.assert(making.threads);

    for ([_]Stage{ .free, .failed }) |wanted| {
        for (&making.slots) |*slot| {
            if (slot.stage.load(.acquire) == wanted) {
                return slot;
            }
        }
    }

    return null;
}

fn any_making(making: *const Making) bool {
    std.debug.assert(making.slots.len == slots_max);
    std.debug.assert(slots_max > 0);

    for (&making.slots) |*slot| {
        if (slot.stage.load(.acquire) == .making) {
            return true;
        }
    }

    return false;
}

test "a name is claimed once while it is made, and says once why it failed" {
    var making: Making = .{
        .threads = true,
    };
    const first = making.claim("2026/12/cat_w400.jpg");

    try std.testing.expect(first == .claimed);
    try std.testing.expect(making.claim("2026/12/cat_w400.jpg") == .making);

    first.claimed.finish(error.TooLarge);

    const failed = making.claim("2026/12/cat_w400.jpg");

    try std.testing.expectEqual(@as(anyerror, error.TooLarge), failed.failed);
    try std.testing.expect(making.claim("2026/12/cat_w400.jpg") == .claimed);
}
