//! A record sealed in its sender's browser (its type's vault is end to end): the record's
//! fields but its title, as one JSON object, sealed with the sender's key. Only that key opens
//! it; the server checks its layout and keeps it as it came. `adapters/apps/vault.js` writes
//! it with WebCrypto.
//!
//!     magic "PUBLRSR1" | holder (16) | nonce (12) | the fields sealed, with their tag
//!
//! AES-256-GCM, bound to the record's type (`publr record <type>`), so a sealed record cannot
//! be passed off as another type's. `holder` is the first 16 bytes of the key's SHA-256, as a
//! sealed file's (`sealed_file.zig`): the key it needs, nothing of what it holds.
const std = @import("std");
const sealed_file = @import("sealed_file.zig");

const Aead = std.crypto.aead.aes_gcm.Aes256Gcm;
const base64 = std.base64.standard;

pub const magic = "PUBLRSR1";
pub const holder_bytes = sealed_file.holder_bytes;
pub const nonce_bytes: u32 = Aead.nonce_length;
pub const tag_bytes: u32 = Aead.tag_length;
pub const head_bytes: u32 = magic.len + holder_bytes + nonce_bytes;
/// The fewest bytes a sealed record has: its head, `{}` and the tag.
pub const bytes_min: u32 = head_bytes + 2 + tag_bytes;

pub const Holder = sealed_file.Holder;

/// The holder a sealed record names; null when its bytes are not one.
pub fn holder_of(bytes: []const u8) ?Holder {
    std.debug.assert(magic.len == 8);
    std.debug.assert(bytes_min > head_bytes);

    if (bytes.len < bytes_min or !std.mem.eql(u8, bytes[0..magic.len], magic)) {
        return null;
    }

    return bytes[magic.len..][0..holder_bytes].*;
}

/// How a sealed record is kept in the values table: its bytes in base64.
pub fn text_of(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(bytes.len >= bytes_min);

    const text = try arena.alloc(u8, base64.Encoder.calcSize(bytes.len));

    return base64.Encoder.encode(text, bytes);
}

/// What `binding` a record of `type_handle` is sealed with.
pub fn binding_of(
    arena: std.mem.Allocator,
    type_handle: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(type_handle.len > 0);

    return std.fmt.allocPrint(arena, "publr record {s}", .{type_handle});
}

/// Seals `fields` (JSON) as a browser does, for tests and tools.
pub fn seal(
    arena: std.mem.Allocator,
    key: sealed_file.Key,
    nonce: [nonce_bytes]u8,
    type_handle: []const u8,
    fields: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(fields.len >= 2);
    std.debug.assert(type_handle.len > 0);

    const bytes = try arena.alloc(u8, head_bytes + fields.len + tag_bytes);
    const holder = sealed_file.holder_of(key);
    const binding = try binding_of(arena, type_handle);
    var tag: [tag_bytes]u8 = undefined;

    @memcpy(bytes[0..magic.len], magic);
    @memcpy(bytes[magic.len..][0..holder_bytes], &holder);
    @memcpy(bytes[magic.len + holder_bytes ..][0..nonce_bytes], &nonce);
    Aead.encrypt(bytes[head_bytes..][0..fields.len], &tag, fields, binding, nonce, key);
    @memcpy(bytes[head_bytes + fields.len ..], &tag);

    return bytes;
}

/// The fields a sealed record holds, opened with `key`; null when the key is not its own or
/// the bytes were changed.
pub fn open(
    arena: std.mem.Allocator,
    key: sealed_file.Key,
    type_handle: []const u8,
    bytes: []const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(type_handle.len > 0);

    const holder = holder_of(bytes) orelse return null;
    const own = sealed_file.holder_of(key);

    if (!std.mem.eql(u8, &holder, &own)) {
        return null;
    }

    const body = bytes[head_bytes .. bytes.len - tag_bytes];
    const nonce = bytes[magic.len + holder_bytes ..][0..nonce_bytes].*;
    const tag = bytes[bytes.len - tag_bytes ..][0..tag_bytes].*;
    const fields = try arena.alloc(u8, body.len);
    const binding = try binding_of(arena, type_handle);

    Aead.decrypt(fields, body, tag, binding, nonce, key) catch return null;

    return fields;
}

test "a sealed record opens with its key and its type only" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();

    const arena = scratch.allocator();
    const key: sealed_file.Key = @splat(7);
    const other: sealed_file.Key = @splat(8);
    const nonce: [nonce_bytes]u8 = @splat(1);
    const fields = "{\"body\":\"I would like the job.\"}";
    const bytes = try seal(arena, key, nonce, "jobs.letter", fields);

    try std.testing.expectEqualSlices(u8, &sealed_file.holder_of(key), &holder_of(bytes).?);
    try std.testing.expectEqualStrings(fields, (try open(arena, key, "jobs.letter", bytes)).?);
    try std.testing.expect(try open(arena, other, "jobs.letter", bytes) == null);
    try std.testing.expect(try open(arena, key, "jobs.note", bytes) == null);
    try std.testing.expect(holder_of("PUBLRSR1short") == null);
    try std.testing.expect(holder_of(fields) == null);

    const changed = try arena.dupe(u8, bytes);

    changed[head_bytes] ^= 1;
    try std.testing.expect(try open(arena, key, "jobs.letter", changed) == null);
    try std.testing.expect(std.mem.startsWith(u8, try text_of(arena, bytes), "UFVCTFJTUj"));
}
