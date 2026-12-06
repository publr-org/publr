//! A file sealed into a vault: the same bytes whoever seals it, the server for a vault it
//! opens or a browser for one only its holder opens (`adapters/apps/vault.js` writes the
//! same layout with WebCrypto).
//!
//! Each file has a key of its own, random, wrapped by the vault's key; the file's name and
//! kind (its meta) and its bytes are sealed with the file's key, the bytes in pieces of
//! `piece_bytes`. Anyone can tell which vault key it needs (`holder`, the first 16 bytes of
//! the key's SHA-256) and how large it is; nobody without the key reads more.
//!
//!     magic "PUBLRSF1" | holder (16) | wrapped file key (12 nonce, 32, 16 tag)
//!     | meta length (u32, big end) | meta sealed | pieces sealed, each with its tag
//!
//! Every part is AES-256-GCM. A piece's nonce is its number (the meta is 0, the pieces count
//! from 1) and whether it is the last, so pieces cannot be reordered, dropped or cut short.
const std = @import("std");

const Aead = std.crypto.aead.aes_gcm.Aes256Gcm;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const magic = "PUBLRSF1";
pub const key_bytes: u32 = Aead.key_length;
pub const holder_bytes: u32 = 16;
pub const piece_bytes: u32 = 64 << 10;
pub const tag_bytes: u32 = Aead.tag_length;
pub const wrapped_bytes: u32 = Aead.nonce_length + key_bytes + tag_bytes;
/// Where the meta's length is, and where the sealed meta starts.
pub const meta_at: u32 = magic.len + holder_bytes + wrapped_bytes;
pub const head_bytes: u32 = meta_at + 4;
pub const meta_max: u32 = 1 << 10;

pub const Key = [key_bytes]u8;
pub const Holder = [holder_bytes]u8;

const wrap_data = "publr file key";

/// The vault key `key` is named by in a sealed file: who may open it.
pub fn holder_of(key: Key) Holder {
    std.debug.assert(key_bytes == 32);
    std.debug.assert(holder_bytes <= Sha256.digest_length);

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&key, &digest, .{});

    return digest[0..holder_bytes].*;
}

/// How many bytes `size` bytes sealed take, with `meta` bytes of meta.
pub fn sealed_size(size: u64, meta: u32) u64 {
    std.debug.assert(meta <= meta_max);
    std.debug.assert(piece_bytes > 0);

    const pieces = @max(1, std.math.divCeil(u64, size, piece_bytes) catch unreachable);

    return head_bytes + meta + tag_bytes + size + pieces * tag_bytes;
}

/// What a sealed file says of itself without a key.
pub const Head = struct {
    holder: Holder,
    /// The sealed meta's length, its tag included.
    meta_len: u32,
    /// How many bytes the file holds once opened.
    size: u64,
};

/// The head of a sealed file whose layout holds together; null for anything else.
pub fn head_of(sealed: []const u8) ?Head {
    std.debug.assert(head_bytes > magic.len);
    std.debug.assert(sealed.len <= std.math.maxInt(u64));

    if (sealed.len < head_bytes or !std.mem.eql(u8, sealed[0..magic.len], magic)) {
        return null;
    }

    const meta_len = std.mem.readInt(u32, sealed[meta_at..][0..4], .big);

    if (meta_len < tag_bytes or meta_len > meta_max + tag_bytes) {
        return null;
    }

    const body_at = @as(u64, head_bytes) + meta_len;

    if (sealed.len < body_at + tag_bytes) {
        return null;
    }

    const body: u64 = sealed.len - body_at;
    const whole = body / (piece_bytes + tag_bytes);
    const rest = body % (piece_bytes + tag_bytes);

    // The last piece is whole or a part with its tag; an empty file is one empty piece.
    if (rest != 0 and rest < tag_bytes) {
        return null;
    }

    const size = whole * piece_bytes + (if (rest == 0) 0 else rest - tag_bytes);

    return .{
        .holder = sealed[magic.len..][0..holder_bytes].*,
        .meta_len = meta_len - tag_bytes,
        .size = size,
    };
}

fn nonce_of(index: u64, last: bool) [Aead.nonce_length]u8 {
    std.debug.assert(Aead.nonce_length == 12);
    std.debug.assert(index < std.math.maxInt(u64));

    var nonce: [Aead.nonce_length]u8 = @splat(0);

    nonce[3] = @intFromBool(last);
    std.mem.writeInt(u64, nonce[4..12], index, .big);

    return nonce;
}

/// `bytes` and their `meta` sealed for the holder of `vault_key`.
pub fn seal(
    allocator: std.mem.Allocator,
    io: std.Io,
    vault_key: Key,
    meta: []const u8,
    bytes: []const u8,
) ![]u8 {
    std.debug.assert(meta.len <= meta_max);
    std.debug.assert(bytes.len <= 1 << 32);

    const total = sealed_size(bytes.len, @intCast(meta.len));
    const sealed = try allocator.alloc(u8, @intCast(total));
    errdefer allocator.free(sealed);

    var file_key: Key = undefined;
    io.random(&file_key);
    defer std.crypto.secureZero(u8, &file_key);

    @memcpy(sealed[0..magic.len], magic);
    @memcpy(sealed[magic.len..][0..holder_bytes], &holder_of(vault_key));

    const wrapped = sealed[magic.len + holder_bytes ..][0..wrapped_bytes];
    const wrap_nonce = wrapped[0..Aead.nonce_length];

    io.random(wrap_nonce);
    Aead.encrypt(
        wrapped[Aead.nonce_length..][0..key_bytes],
        wrapped[Aead.nonce_length + key_bytes ..][0..tag_bytes],
        &file_key,
        wrap_data,
        wrap_nonce.*,
        vault_key,
    );
    std.mem.writeInt(u32, sealed[meta_at..][0..4], @intCast(meta.len + tag_bytes), .big);

    var at: usize = head_bytes;

    seal_piece(sealed[at..][0 .. meta.len + tag_bytes], meta, file_key, 0, false);
    at += meta.len + tag_bytes;

    var index: u64 = 1;
    var from: usize = 0;

    while (true) : (index += 1) {
        const length = @min(piece_bytes, bytes.len - from);
        const last = from + length == bytes.len;

        const out = sealed[at..][0 .. length + tag_bytes];

        seal_piece(out, bytes[from..][0..length], file_key, index, last);
        at += length + tag_bytes;
        from += length;

        if (last) {
            break;
        }
    }

    std.debug.assert(at == sealed.len);

    return sealed;
}

fn seal_piece(out: []u8, plain: []const u8, key: Key, index: u64, last: bool) void {
    std.debug.assert(out.len == plain.len + tag_bytes);
    std.debug.assert(plain.len <= piece_bytes);

    const tag = out[plain.len..][0..tag_bytes];

    Aead.encrypt(out[0..plain.len], tag, plain, "", nonce_of(index, last), key);
}

pub const Opened = struct {
    meta: []u8,
    bytes: []u8,
};

/// The meta and bytes `sealed` holds; error.Sealed when `vault_key` does not open it or it
/// was changed.
pub fn open(allocator: std.mem.Allocator, vault_key: Key, sealed: []const u8) !Opened {
    std.debug.assert(sealed.len <= std.math.maxInt(u64));
    std.debug.assert(head_bytes > 0);

    const head = head_of(sealed) orelse return error.Sealed;

    if (!std.mem.eql(u8, &head.holder, &holder_of(vault_key))) {
        return error.Sealed;
    }

    const wrapped = sealed[magic.len + holder_bytes ..][0..wrapped_bytes];
    var file_key: Key = undefined;
    defer std.crypto.secureZero(u8, &file_key);

    Aead.decrypt(
        &file_key,
        wrapped[Aead.nonce_length..][0..key_bytes],
        wrapped[Aead.nonce_length + key_bytes ..][0..tag_bytes].*,
        wrap_data,
        wrapped[0..Aead.nonce_length].*,
        vault_key,
    ) catch return error.Sealed;

    const meta = try allocator.alloc(u8, head.meta_len);
    errdefer allocator.free(meta);
    const bytes = try allocator.alloc(u8, @intCast(head.size));
    errdefer allocator.free(bytes);

    var at: usize = head_bytes;

    try open_piece(meta, sealed[at..][0 .. meta.len + tag_bytes], file_key, 0, false);
    at += meta.len + tag_bytes;

    var index: u64 = 1;
    var into: usize = 0;

    while (true) : (index += 1) {
        const length = @min(piece_bytes, bytes.len - into);
        const last = into + length == bytes.len;

        const piece = sealed[at..][0 .. length + tag_bytes];

        try open_piece(bytes[into..][0..length], piece, file_key, index, last);
        at += length + tag_bytes;
        into += length;

        if (last) {
            break;
        }
    }

    if (at != sealed.len) {
        return error.Sealed;
    }

    return .{
        .meta = meta,
        .bytes = bytes,
    };
}

fn open_piece(out: []u8, sealed: []const u8, key: Key, index: u64, last: bool) !void {
    std.debug.assert(sealed.len == out.len + tag_bytes);
    std.debug.assert(out.len <= piece_bytes);

    Aead.decrypt(
        out,
        sealed[0..out.len],
        sealed[out.len..][0..tag_bytes].*,
        "",
        nonce_of(index, last),
        key,
    ) catch return error.Sealed;
}

test "a sealed file opens with its vault's key only, and tells its holder and size without" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const key: Key = @splat(7);
    const other: Key = @splat(8);
    const sizes = [_]usize{ 0, 1, piece_bytes - 1, piece_bytes, piece_bytes + 1, 3 * piece_bytes };

    for (sizes) |size| {
        const bytes = try allocator.alloc(u8, size);
        defer allocator.free(bytes);
        @memset(bytes, 'x');

        const sealed = try seal(allocator, io, key, "{\"name\":\"cv.pdf\"}", bytes);
        defer allocator.free(sealed);

        const head = head_of(sealed).?;

        try std.testing.expectEqual(@as(u64, size), head.size);
        try std.testing.expectEqualSlices(u8, &holder_of(key), &head.holder);
        try std.testing.expectEqual(sealed_size(size, 17), sealed.len);

        const opened = try open(allocator, key, sealed);
        defer allocator.free(opened.meta);
        defer allocator.free(opened.bytes);

        try std.testing.expectEqualStrings("{\"name\":\"cv.pdf\"}", opened.meta);
        try std.testing.expectEqualSlices(u8, bytes, opened.bytes);
        try std.testing.expectError(error.Sealed, open(allocator, other, sealed));

        // A changed byte, or a file cut short, does not open.
        sealed[sealed.len - 1] ^= 1;
        try std.testing.expectError(error.Sealed, open(allocator, key, sealed));
    }

    try std.testing.expect(head_of("PUBLRSF1") == null);
    const plain: [200]u8 = @splat('x');

    try std.testing.expect(head_of(&plain) == null);
}
