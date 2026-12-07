//! `--wait <seconds>` on a command whose operation says what counts as new (`waited`, given
//! its answer before and now): the command asks again every few seconds, each time in a
//! transaction of its own, until it is new or the time is up, and prints the answer then. It
//! waits in its own process; the site's server answers everyone meanwhile.
const std = @import("std");

pub const seconds_max: u32 = 3600;
pub const poll_ms: u32 = 3000;

pub const Taken = struct {
    seconds: u32,
    /// The arguments without `--wait <seconds>`.
    rest: []const []const u8,
};

/// `--wait <seconds>` taken out of `args`; null when it is not there. A number that is not
/// one, or past an hour, is an error.
pub fn take(arena: std.mem.Allocator, args: []const []const u8) !?Taken {
    std.debug.assert(args.len < 1 << 16);

    for (args, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--wait")) {
            continue;
        }

        if (index + 1 >= args.len) {
            return error.Invalid;
        }

        const seconds = std.fmt.parseInt(u32, args[index + 1], 10) catch return error.Invalid;

        if (seconds == 0 or seconds > seconds_max) {
            return error.Invalid;
        }

        const rest = try std.mem.concat(arena, []const u8, &.{
            args[0..index],
            args[index + 2 ..],
        });

        std.debug.assert(rest.len + 2 == args.len);

        return .{
            .seconds = seconds,
            .rest = rest,
        };
    }

    return null;
}

test "--wait is taken out with its seconds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const taken = (try take(arena, &.{ "--branch", "b", "--wait", "60" })).?;

    try std.testing.expectEqual(@as(u32, 60), taken.seconds);
    try std.testing.expectEqual(@as(usize, 2), taken.rest.len);
    try std.testing.expectEqual(@as(?Taken, null), try take(arena, &.{ "--branch", "b" }));
    try std.testing.expectError(error.Invalid, take(arena, &.{"--wait"}));
    try std.testing.expectError(error.Invalid, take(arena, &.{ "--wait", "0" }));
    try std.testing.expectError(error.Invalid, take(arena, &.{ "--wait", "9999" }));
}
