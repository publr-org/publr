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
    /// The meta's length once opened, its tag not included.
    meta_len: u32,
    /// How many bytes the file holds once opened.
    size: u64,
    /// Where its first piece starts.
    body_at: u64,
};

/// The head of a sealed file whose layout holds together; null for anything else.
pub fn head_of(sealed: []const u8) ?Head {
    std.debug.assert(head_bytes > magic.len);
    std.debug.assert(sealed.len <= std.math.maxInt(u64));

    if (sealed.len < head_bytes) {
        return null;
    }

    return head_from(sealed[0..head_bytes], sealed.len);
}

/// The head of a sealed file of `total` bytes from its first `head_bytes`, read on their
/// own; null when the layout does not hold together.
pub fn head_from(first: *const [head_bytes]u8, total: u64) ?Head {
    std.debug.assert(head_bytes > magic.len);
    std.debug.assert(piece_bytes > tag_bytes);

    if (!std.mem.eql(u8, first[0..magic.len], magic)) {
        return null;
    }

    const meta_len = std.mem.readInt(u32, first[meta_at..][0..4], .big);

    if (meta_len < tag_bytes or meta_len > meta_max + tag_bytes) {
        return null;
    }

    const body_at = @as(u64, head_bytes) + meta_len;

    if (total < body_at + tag_bytes) {
        return null;
    }

    const body: u64 = total - body_at;
    const whole = body / (piece_bytes + tag_bytes);
    const rest = body % (piece_bytes + tag_bytes);

    // The last piece is whole or a part with its tag; an empty file is one empty piece.
    if (rest != 0 and rest < tag_bytes) {
        return null;
    }

    const size = whole * piece_bytes + (if (rest == 0) 0 else rest - tag_bytes);

    return .{
        .holder = first[magic.len..][0..holder_bytes].*,
        .meta_len = meta_len - tag_bytes,
        .size = size,
        .body_at = body_at,
    };
}

/// Where a piece of the bytes is in a sealed file: `at`, `len` bytes and its tag.
pub const Piece = struct {
    at: u64,
    len: u32,
    last: bool,
};

/// Piece `index` (the first is 1) of the bytes `head` says the file holds.
pub fn piece_of(head: Head, index: u64) Piece {
    std.debug.assert(index >= 1);
    std.debug.assert((index - 1) * piece_bytes <= head.size);

    const from = (index - 1) * piece_bytes;
    const len: u32 = @intCast(@min(piece_bytes, head.size - from));

    return .{
        .at = head.body_at + (index - 1) * (piece_bytes + tag_bytes),
        .len = len,
        .last = from + len == head.size,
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

/// How many bytes a sealed file's head and its meta take: what `seal_head` writes.
pub fn head_size(meta: u32) u32 {
    std.debug.assert(meta <= meta_max);
    std.debug.assert(head_bytes > 0);

    return head_bytes + meta + tag_bytes;
}

/// The head and the sealed `meta` of a file for the holder of `vault_key`, into `out`
/// (`head_size` bytes); `file_key` is set to the key its pieces are sealed with.
pub fn seal_head(io: std.Io, vault_key: Key, meta: []const u8, out: []u8, file_key: *Key) void {
    std.debug.assert(meta.len <= meta_max);
    std.debug.assert(out.len == head_size(@intCast(meta.len)));

    io.random(file_key);

    @memcpy(out[0..magic.len], magic);
    @memcpy(out[magic.len..][0..holder_bytes], &holder_of(vault_key));

    const wrapped = out[magic.len + holder_bytes ..][0..wrapped_bytes];
    const wrap_nonce = wrapped[0..Aead.nonce_length];

    io.random(wrap_nonce);
    Aead.encrypt(
        wrapped[Aead.nonce_length..][0..key_bytes],
        wrapped[Aead.nonce_length + key_bytes ..][0..tag_bytes],
        file_key,
        wrap_data,
        wrap_nonce.*,
        vault_key,
    );
    std.mem.writeInt(u32, out[meta_at..][0..4], @intCast(meta.len + tag_bytes), .big);
    seal_piece(out[head_bytes..], meta, file_key.*, 0, false);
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
    defer std.crypto.secureZero(u8, &file_key);

    const head_len = head_size(@intCast(meta.len));

    seal_head(io, vault_key, meta, sealed[0..head_len], &file_key);

    const head = head_of(sealed).?;
    var index: u64 = 1;

    while (true) : (index += 1) {
        const piece = piece_of(head, index);
        const from = (index - 1) * piece_bytes;
        const out = sealed[@intCast(piece.at)..][0 .. piece.len + tag_bytes];

        seal_piece(out, bytes[@intCast(from)..][0..piece.len], file_key, index, piece.last);

        if (piece.last) {
            break;
        }
    }

    return sealed;
}

/// Piece `index` of a file's bytes, `plain`, sealed into `out` with its tag after it.
pub fn seal_piece(out: []u8, plain: []const u8, key: Key, index: u64, last: bool) void {
    std.debug.assert(out.len == plain.len + tag_bytes);
    std.debug.assert(plain.len <= @max(piece_bytes, meta_max));

    const tag = out[plain.len..][0..tag_bytes];

    Aead.encrypt(out[0..plain.len], tag, plain, "", nonce_of(index, last), key);
}

pub const Opened = struct {
    meta: []u8,
    bytes: []u8,
};

/// The key the pieces of the file whose head is `first` are sealed with, unwrapped with
/// `vault_key`; error.Sealed when it is not the key that file names, or was changed.
pub fn file_key_of(vault_key: Key, first: *const [head_bytes]u8) error{Sealed}!Key {
    std.debug.assert(first.len == head_bytes);
    std.debug.assert(wrapped_bytes > key_bytes);

    if (!std.mem.eql(u8, first[magic.len..][0..holder_bytes], &holder_of(vault_key))) {
        return error.Sealed;
    }

    const wrapped = first[magic.len + holder_bytes ..][0..wrapped_bytes];
    var file_key: Key = undefined;

    Aead.decrypt(
        &file_key,
        wrapped[Aead.nonce_length..][0..key_bytes],
        wrapped[Aead.nonce_length + key_bytes ..][0..tag_bytes].*,
        wrap_data,
        wrapped[0..Aead.nonce_length].*,
        vault_key,
    ) catch return error.Sealed;

    return file_key;
}

/// The meta and bytes `sealed` holds; error.Sealed when `vault_key` does not open it or it
/// was changed.
pub fn open(allocator: std.mem.Allocator, vault_key: Key, sealed: []const u8) !Opened {
    std.debug.assert(sealed.len <= std.math.maxInt(u64));
    std.debug.assert(head_bytes > 0);

    const head = head_of(sealed) orelse return error.Sealed;
    var file_key = try file_key_of(vault_key, sealed[0..head_bytes]);
    defer std.crypto.secureZero(u8, &file_key);

    const meta = try allocator.alloc(u8, head.meta_len);
    errdefer allocator.free(meta);
    const bytes = try allocator.alloc(u8, @intCast(head.size));
    errdefer allocator.free(bytes);

    try open_piece(meta, sealed[head_bytes..][0 .. meta.len + tag_bytes], file_key, 0, false);

    var index: u64 = 1;

    while (true) : (index += 1) {
        const piece = piece_of(head, index);
        const into = (index - 1) * piece_bytes;
        const sealed_piece = sealed[@intCast(piece.at)..][0 .. piece.len + tag_bytes];

        const plain = bytes[@intCast(into)..][0..piece.len];

        try open_piece(plain, sealed_piece, file_key, index, piece.last);

        if (piece.last) {
            break;
        }
    }

    return .{
        .meta = meta,
        .bytes = bytes,
    };
}

/// Piece `index` of a file, `sealed` with its tag, opened into `out`; error.Sealed when it
/// was changed, moved or cut short.
pub fn open_piece(out: []u8, sealed: []const u8, key: Key, index: u64, last: bool) !void {
    std.debug.assert(sealed.len == out.len + tag_bytes);
    std.debug.assert(out.len <= @max(piece_bytes, meta_max));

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
