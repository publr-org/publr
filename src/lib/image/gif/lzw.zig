//! The compressed pixels of one GIF picture: codes of 3 to 12 bits in blocks of up to 255
//! bytes, each a string of colour numbers.

const std = @import("std");
const Error = @import("../../image.zig").Error;

const codes_max: u32 = 4096;

pub const Stream = struct {
    bytes: []const u8,
    /// How much of `bytes` the picture took, its closing block included once `next` is null.
    taken: usize = 0,
    block_left: u32 = 0,
    bits: u32 = 0,
    bits_len: u5 = 0,
    clear_code: u16,
    code_len: u5,
    codes_len: u32,
    previous: ?u16 = null,
    ended: bool = false,
    prefixes: [codes_max]u16 = undefined,
    suffixes: [codes_max]u8 = undefined,
    string: [codes_max]u8 = undefined,

    pub fn init(bytes: []const u8, code_bits: u8) Error!Stream {
        if (code_bits < 2 or code_bits > 8) {
            return error.Decode;
        }

        const clear_code = @as(u16, 1) << @intCast(code_bits);
        var stream: Stream = .{
            .bytes = bytes,
            .clear_code = clear_code,
            .code_len = @intCast(code_bits + 1),
            .codes_len = clear_code + 2,
        };

        for (stream.suffixes[0..clear_code], 0..) |*suffix, index| {
            suffix.* = @intCast(index);
        }

        std.debug.assert(stream.codes_len <= 258);

        return stream;
    }

    /// The next string of colour numbers, the stream's own until the call after; null once
    /// the picture is over.
    pub fn next(stream: *Stream) Error!?[]const u8 {
        std.debug.assert(stream.codes_len <= codes_max);

        // Every turn takes a code's bits.
        while (try stream.code()) |code_read| {
            if (code_read == stream.clear_code) {
                stream.code_len = @intCast(@ctz(stream.clear_code) + 1);
                stream.codes_len = stream.clear_code + 2;
                stream.previous = null;
                continue;
            }

            if (code_read == stream.clear_code + 1) {
                break;
            }

            return try stream.string_of(code_read);
        }

        try stream.finish();

        return null;
    }

    fn string_of(stream: *Stream, code_read: u16) Error![]const u8 {
        std.debug.assert(code_read != stream.clear_code);

        const previous = stream.previous orelse {
            if (code_read >= stream.clear_code) {
                return error.Decode;
            }

            stream.previous = code_read;
            stream.string[codes_max - 1] = @intCast(code_read);

            return stream.string[codes_max - 1 ..];
        };

        if (code_read > stream.codes_len) {
            return error.Decode;
        }

        // The one code not yet known: the string before, and its own first number again.
        const repeats = code_read == stream.codes_len;
        const unwound = stream.unwind(if (repeats) previous else code_read, @intFromBool(repeats));

        if (repeats) {
            stream.string[codes_max - 1] = unwound[0];
        }

        if (stream.codes_len < codes_max) {
            stream.prefixes[stream.codes_len] = previous;
            stream.suffixes[stream.codes_len] = unwound[0];
            stream.codes_len += 1;

            const full = stream.codes_len == @as(u32, 1) << stream.code_len;

            if (full and stream.code_len < 12) {
                stream.code_len += 1;
            }
        } else if (repeats) {
            return error.Decode;
        }

        stream.previous = code_read;

        return unwound;
    }

    /// A known code's string, written from the buffer's end back, `spare` bytes short of it.
    fn unwind(stream: *Stream, start: u16, spare: u32) []u8 {
        std.debug.assert(start < stream.codes_len);
        std.debug.assert(spare <= 1);

        var at: u32 = codes_max - spare;
        var code_at = start;

        // A code's prefix is always an older one, so this ends.
        while (code_at > stream.clear_code) {
            at -= 1;
            stream.string[at] = stream.suffixes[code_at];

            std.debug.assert(stream.prefixes[code_at] < code_at);

            code_at = stream.prefixes[code_at];
        }

        at -= 1;
        stream.string[at] = @intCast(code_at);

        return stream.string[at..];
    }

    fn code(stream: *Stream) Error!?u16 {
        std.debug.assert(stream.code_len >= 3 and stream.code_len <= 12);

        while (stream.bits_len < stream.code_len) {
            const more = try stream.byte() orelse return null;

            stream.bits |= @as(u32, more) << stream.bits_len;
            stream.bits_len += 8;
        }

        const mask = (@as(u32, 1) << stream.code_len) - 1;
        const found: u16 = @intCast(stream.bits & mask);

        stream.bits >>= stream.code_len;
        stream.bits_len -= stream.code_len;

        return found;
    }

    /// The next byte across the blocks; null at the empty block that closes them.
    fn byte(stream: *Stream) Error!?u8 {
        std.debug.assert(stream.taken <= stream.bytes.len);

        if (stream.ended) {
            return null;
        }

        if (stream.block_left == 0) {
            stream.block_left = try stream.raw();

            if (stream.block_left == 0) {
                stream.ended = true;

                return null;
            }
        }

        stream.block_left -= 1;

        return try stream.raw();
    }

    fn raw(stream: *Stream) Error!u8 {
        std.debug.assert(stream.taken <= stream.bytes.len);

        if (stream.taken == stream.bytes.len) {
            return error.Decode;
        }

        defer stream.taken += 1;

        return stream.bytes[stream.taken];
    }

    /// Past what is left of the blocks, once the pixels are over; no code is read.
    pub fn finish(stream: *Stream) Error!void {
        // Every turn takes a byte.
        while (try stream.byte()) |_| {}

        std.debug.assert(stream.ended);
    }
};

test "Stream: a picture's strings, refused when the bytes end or the size is unknown" {
    // Clear, 1, the code not yet known (1 1), 2, the end: three bits each.
    const codes = [_]u16{ 4, 1, 6, 2, 5 };
    var packed_codes: u16 = 0;

    for (codes, 0..) |code, index| {
        packed_codes |= code << @intCast(index * 3);
    }

    var whole = [_]u8{ 2, 0, 0, 0 };

    std.mem.writeInt(u16, whole[1..3], packed_codes, .little);

    var stream = try Stream.init(&whole, 2);

    try std.testing.expectEqualSlices(u8, &.{1}, (try stream.next()).?);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1 }, (try stream.next()).?);
    try std.testing.expectEqualSlices(u8, &.{2}, (try stream.next()).?);
    try std.testing.expect(try stream.next() == null);
    try std.testing.expectEqual(whole.len, stream.taken);

    var cut = try Stream.init(whole[0..2], 2);

    try std.testing.expectEqualSlices(u8, &.{1}, (try cut.next()).?);
    try std.testing.expectError(error.Decode, cut.next());
    try std.testing.expectError(error.Decode, Stream.init(&whole, 9));
    try std.testing.expectError(error.Decode, Stream.init(&whole, 0));
}
