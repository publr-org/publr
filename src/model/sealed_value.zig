//! One record value sealed with its vault's key: what a type in a vault keeps in the database
//! (`record_values`, a version's document, a scheduled change) in place of the value.
//!
//! `sv1:` then base64 (URL-safe, no padding) of the nonce, the sealed value and its tag
//! (AES-256-GCM). The value keeps its kind: a tag byte (`t` text, `i` whole number, `r`
//! decimal) before its bytes, so it opens back exactly as it was written.
//!
//! Sealing is repeatable: the nonce is a keyed hash of where the value lives (`context`: the
//! record and the field) and the value itself, so writing the same value again gives the same
//! bytes (a save, a merge, a definition change rewriting every record shows no change), while
//! the same value in another record or field seals differently. The context is also the
//! sealed data's associated data: a value moved to another record or field does not open.
const std = @import("std");

const Aead = std.crypto.aead.aes_gcm.Aes256Gcm;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

pub const prefix = "sv1:";
pub const key_bytes: u32 = Aead.key_length;
pub const Key = [key_bytes]u8;
const nonce_label = "publr value nonce";
/// The longest value sealed: a field's text at most (`field.zig` limits).
pub const value_bytes_max: u32 = 1 << 20;

pub const Value = union(enum) {
    text: []const u8,
    integer: i64,
    real: f64,
};

/// Whether `stored` is a sealed value (and not the value itself).
pub fn is_sealed(stored: []const u8) bool {
    return std.mem.startsWith(u8, stored, prefix);
}

/// `value` sealed for `context` (the record and the field it belongs to), as text to store.
pub fn seal(
    arena: std.mem.Allocator,
    key: Key,
    context: []const u8,
    value: Value,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(context.len > 0);

    const plain = try plain_of(arena, value);
    var nonce: [Aead.nonce_length]u8 = undefined;
    var hmac = Hmac.init(&key);

    hmac.update(nonce_label);
    hmac.update(&.{0});
    hmac.update(context);
    hmac.update(&.{0});
    hmac.update(plain);

    var mac: [Hmac.mac_length]u8 = undefined;

    hmac.final(&mac);
    @memcpy(&nonce, mac[0..Aead.nonce_length]);

    const raw = try arena.alloc(u8, Aead.nonce_length + plain.len + Aead.tag_length);
    const sealed = raw[Aead.nonce_length..][0..plain.len];
    const tag = raw[Aead.nonce_length + plain.len ..][0..Aead.tag_length];

    @memcpy(raw[0..Aead.nonce_length], &nonce);
    Aead.encrypt(sealed, tag, plain, context, nonce, key);

    const text = try arena.alloc(u8, prefix.len + base64.Encoder.calcSize(raw.len));

    @memcpy(text[0..prefix.len], prefix);
    _ = base64.Encoder.encode(text[prefix.len..], raw);

    return text;
}

/// The value `stored` seals for `context`; null when it is no sealed value, or does not
/// open with this key for this context (another vault's, moved, or damaged).
pub fn open(
    arena: std.mem.Allocator,
    key: Key,
    context: []const u8,
    stored: []const u8,
) error{OutOfMemory}!?Value {
    std.debug.assert(context.len > 0);

    if (!is_sealed(stored)) {
        return null;
    }

    const encoded = stored[prefix.len..];
    const size = base64.Decoder.calcSizeForSlice(encoded) catch return null;

    if (size < Aead.nonce_length + Aead.tag_length + 1 or size > value_bytes_max + 64) {
        return null;
    }

    const raw = try arena.alloc(u8, size);

    base64.Decoder.decode(raw, encoded) catch return null;

    const plain_len = size - Aead.nonce_length - Aead.tag_length;
    const plain = try arena.alloc(u8, plain_len);
    const nonce = raw[0..Aead.nonce_length].*;
    const tag = raw[Aead.nonce_length + plain_len ..][0..Aead.tag_length].*;

    Aead.decrypt(plain, raw[Aead.nonce_length..][0..plain_len], tag, context, nonce, key) catch
        return null;

    return value_of(plain);
}

/// The row a field with `.lookup` keeps its fingerprint in, beside its sealed value: `~`
/// appears in no field path, so the row is never read as a value.
pub const lookup_suffix = "~lookup";
const fingerprint_label = "publr lookup";
pub const fingerprint_bytes: u32 = 16;

/// `field`'s fingerprint row name.
pub fn lookup_field(arena: std.mem.Allocator, field: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(field.len > 0);

    return std.fmt.allocPrint(arena, "{s}" ++ lookup_suffix, .{field});
}

/// The keyed fingerprint of a value of `field`: what an exact lookup compares. The vault's
/// key and the field are in it, so it says nothing of the value to whoever lacks the key;
/// equal values of the field share it.
pub fn fingerprint(
    arena: std.mem.Allocator,
    key: Key,
    field: []const u8,
    text: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(field.len > 0);

    var hmac = Hmac.init(&key);
    var mac: [Hmac.mac_length]u8 = undefined;

    hmac.update(fingerprint_label);
    hmac.update(&.{0});
    hmac.update(field);
    hmac.update(&.{0});
    hmac.update(text);
    hmac.final(&mac);

    const hex = std.fmt.bytesToHex(mac[0..fingerprint_bytes].*, .lower);

    return arena.dupe(u8, &hex);
}

/// Where a record's value lives, as its sealing is bound to: `<record>.<field>`.
pub fn context_of(arena: std.mem.Allocator, record: []const u8, field: []const u8) ![]const u8 {
    std.debug.assert(record.len > 0);
    std.debug.assert(field.len > 0);

    return std.fmt.allocPrint(arena, "{s}.{s}", .{ record, field });
}

fn plain_of(arena: std.mem.Allocator, value: Value) error{OutOfMemory}![]const u8 {
    switch (value) {
        .text => |text| {
            std.debug.assert(text.len <= value_bytes_max);

            const plain = try arena.alloc(u8, 1 + text.len);

            plain[0] = 't';
            @memcpy(plain[1..], text);

            return plain;
        },
        .integer => |number| {
            const plain = try arena.alloc(u8, 9);

            plain[0] = 'i';
            std.mem.writeInt(i64, plain[1..9], number, .little);

            return plain;
        },
        .real => |number| {
            const plain = try arena.alloc(u8, 9);

            plain[0] = 'r';
            std.mem.writeInt(u64, plain[1..9], @bitCast(number), .little);

            return plain;
        },
    }
}

fn value_of(plain: []const u8) ?Value {
    std.debug.assert(plain.len <= value_bytes_max + 1);

    if (plain.len == 0) {
        return null;
    }

    return switch (plain[0]) {
        't' => .{
            .text = plain[1..],
        },
        'i' => if (plain.len == 9) .{
            .integer = std.mem.readInt(i64, plain[1..9], .little),
        } else null,
        'r' => if (plain.len == 9) .{
            .real = @bitCast(std.mem.readInt(u64, plain[1..9], .little)),
        } else null,
        else => null,
    };
}

test "a value seals to the same bytes in its place, differently elsewhere, and opens back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: Key = @splat(7);
    const here = try context_of(arena, "r1", "diagnosis");
    const sealed = try seal(arena, key, here, .{
        .text = "Asthma",
    });

    try std.testing.expect(is_sealed(sealed));
    try std.testing.expect(std.mem.indexOf(u8, sealed, "Asthma") == null);
    try std.testing.expectEqualStrings(sealed, try seal(arena, key, here, .{
        .text = "Asthma",
    }));

    const elsewhere = try seal(arena, key, try context_of(arena, "r2", "diagnosis"), .{
        .text = "Asthma",
    });

    try std.testing.expect(!std.mem.eql(u8, sealed, elsewhere));
    try std.testing.expectEqualStrings("Asthma", (try open(arena, key, here, sealed)).?.text);

    // Moved to another record, or opened with another key: it does not open.
    const moved = try context_of(arena, "r2", "diagnosis");

    try std.testing.expect(try open(arena, key, moved, sealed) == null);
    try std.testing.expect(try open(arena, @splat(8), here, sealed) == null);
    try std.testing.expect(try open(arena, key, here, "Asthma") == null);
}

test "numbers keep their kind through sealing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: Key = @splat(1);
    const at = try context_of(arena, "r1", "count");
    const whole = try seal(arena, key, at, .{
        .integer = -42,
    });
    const decimal = try seal(arena, key, at, .{
        .real = 3.25,
    });

    try std.testing.expectEqual(@as(i64, -42), (try open(arena, key, at, whole)).?.integer);
    try std.testing.expectEqual(@as(f64, 3.25), (try open(arena, key, at, decimal)).?.real);
}

test "a fingerprint is the same for the same value of the field, and says nothing of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: Key = @splat(3);
    const one = try fingerprint(arena, key, "pesel", "90010112345");

    try std.testing.expectEqualStrings(one, try fingerprint(arena, key, "pesel", "90010112345"));
    const other_value = try fingerprint(arena, key, "pesel", "90010112346");
    const other_field = try fingerprint(arena, key, "phone", "90010112345");

    try std.testing.expect(!std.mem.eql(u8, one, other_value));
    try std.testing.expect(!std.mem.eql(u8, one, other_field));
    try std.testing.expect(std.mem.indexOf(u8, one, "9001") == null);
}
