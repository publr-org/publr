//! A recovery code: random bytes a person keeps (printed, or in a password manager) to open
//! the project's key when every passkey is lost. Written as Crockford base32 in groups of
//! four (`7KQ2-M4XD-…`), read back forgiving case, spaces, dashes and the letters people
//! mistake for digits.
const std = @import("std");

pub const bytes_len: u32 = 20;
/// 160 bits, 32 characters.
pub const chars_len: u32 = bytes_len * 8 / 5;
const group_len: u32 = 4;
/// The code as shown: its characters and a dash between each group.
pub const text_len: u32 = chars_len + chars_len / group_len - 1;
const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub const Bytes = [bytes_len]u8;
pub const Text = [text_len]u8;

/// `code` as a person reads it: `7KQ2-M4XD-…`.
pub fn text_of(code: Bytes) Text {
    std.debug.assert(alphabet.len == 32);
    std.debug.assert(chars_len % group_len == 0);

    var text: Text = undefined;
    var written: u32 = 0;

    for (0..chars_len) |index| {
        if (index > 0 and index % group_len == 0) {
            text[written] = '-';
            written += 1;
        }

        text[written] = alphabet[five_bits(code, @intCast(index))];
        written += 1;
    }

    std.debug.assert(written == text_len);

    return text;
}

fn five_bits(code: Bytes, index: u32) u5 {
    std.debug.assert(index < chars_len);

    const bit = index * 5;
    const byte = bit / 8;
    const high: u16 = @as(u16, code[byte]) << 8;
    const low: u16 = if (byte + 1 < bytes_len) code[byte + 1] else 0;
    const shift: u4 = @intCast(11 - bit % 8);

    return @truncate((high | low) >> shift);
}

/// The bytes `text` names; null when it is not a whole code.
pub fn bytes_of(text: []const u8) ?Bytes {
    std.debug.assert(bytes_len * 8 == chars_len * 5);

    if (text.len > text_len * 2) {
        return null;
    }

    var code: Bytes = @splat(0);
    var count: u32 = 0;

    for (text) |char| {
        if (char == '-' or char == ' ') {
            continue;
        }

        const value = value_of(char) orelse return null;

        if (count == chars_len) {
            return null;
        }

        put_five_bits(&code, count, value);
        count += 1;
    }

    return if (count == chars_len) code else null;
}

fn put_five_bits(code: *Bytes, index: u32, value: u5) void {
    std.debug.assert(index < chars_len);

    const bit = index * 5;
    const byte = bit / 8;
    const shift: u4 = @intCast(11 - bit % 8);
    const spread: u16 = @as(u16, value) << shift;

    code[byte] |= @truncate(spread >> 8);

    if (byte + 1 < bytes_len) {
        code[byte + 1] |= @truncate(spread);
    }
}

fn value_of(char: u8) ?u5 {
    const upper = std.ascii.toUpper(char);
    const read: u8 = switch (upper) {
        'O' => '0',
        'I', 'L' => '1',
        else => upper,
    };
    const index = std.mem.indexOfScalar(u8, alphabet, read) orelse return null;

    std.debug.assert(index < 32);

    return @intCast(index);
}

test "a code reads back from how it is shown, forgiving how a person types it" {
    var code: Bytes = undefined;

    for (&code, 0..) |*byte, index| {
        byte.* = @intCast(index * 37 % 256);
    }

    const text = text_of(code);

    try std.testing.expectEqual(@as(usize, 39), text.len);
    try std.testing.expectEqual(@as(u8, '-'), text[4]);
    try std.testing.expectEqualSlices(u8, &code, &bytes_of(&text).?);

    var typed: Text = text;

    for (&typed) |*char| {
        char.* = std.ascii.toLower(char.*);
    }

    try std.testing.expectEqualSlices(u8, &code, &bytes_of(&typed).?);
    try std.testing.expectEqualSlices(u8, &code, &bytes_of(&("  ".* ++ text)).?);
    try std.testing.expect(bytes_of(text[0 .. text.len - 1]) == null);
    try std.testing.expect(bytes_of(&(text ++ "A".*)) == null);
    try std.testing.expect(bytes_of("not a code at all, U is never in one") == null);
    try std.testing.expect(bytes_of("") == null);
}

test "every code of all zeros or all ones reads back" {
    const zeros: Bytes = @splat(0);
    const ones: Bytes = @splat(0xff);

    try std.testing.expectEqualSlices(u8, &zeros, &bytes_of(&text_of(zeros)).?);
    try std.testing.expectEqualSlices(u8, &ones, &bytes_of(&text_of(ones)).?);
    try std.testing.expectEqualStrings("0000", text_of(zeros)[0..4]);
}
