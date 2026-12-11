//! A relay's round trip state, so the relay keeps nothing: where to send the browser back,
//! the site's own state, when it runs out, and the nonce of the cookie set in the browser
//! that started it. Sealed under the relay's key and bound to the provider, it rides as the
//! OAuth `state`; a changed, old, other-provider or other-browser one does not open.

const std = @import("std");
const relay = @import("../relay.zig");
const secrets = @import("../secrets.zig");

const base64 = std.base64.url_safe_no_pad;

/// How long an owner has at the provider.
pub const lasting_ms: i64 = 10 * 60 * 1000;
/// The browser's nonce: 16 random bytes, hex.
pub const nonce_len: u32 = 32;
pub const sealed_len_max: u32 = 2048;

pub const Note = struct {
    return_url: []const u8,
    state: []const u8,
    nonce: []const u8,
    expires_at_ms: i64,
};

fn bound_of(buffer: *[64]u8, provider: []const u8) []const u8 {
    std.debug.assert(provider.len > 0 and provider.len <= 32);
    std.debug.assert(buffer.len >= 64);

    return std.fmt.bufPrint(buffer, "publr relay state/{s}", .{provider}) catch unreachable;
}

/// The note, sealed and written as base64url for the `state` parameter.
pub fn seal(
    arena: std.mem.Allocator,
    io: std.Io,
    key: secrets.Key,
    provider: []const u8,
    note: Note,
) ![]const u8 {
    std.debug.assert(relay.valid_return(note.return_url));
    std.debug.assert(note.nonce.len == nonce_len);

    var buffer: [64]u8 = undefined;
    // JSON at the edge: sealed into the `state` sent through the browser to the provider.
    const text = try std.json.Stringify.valueAlloc(arena, note, .{});
    const sealed = try secrets.seal_bound(arena, io, key, bound_of(&buffer, provider), text);
    const out = try arena.alloc(u8, base64.Encoder.calcSize(sealed.len));

    std.debug.assert(out.len <= sealed_len_max);

    return base64.Encoder.encode(out, sealed);
}

/// The note `text` holds, when it opens under the key for this provider, has not run out
/// by `now_ms`, and was started in the browser holding `nonce`; null for anything else.
pub fn open(
    arena: std.mem.Allocator,
    key: secrets.Key,
    provider: []const u8,
    text: []const u8,
    nonce: []const u8,
    now_ms: i64,
) !?Note {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(provider.len > 0);

    if (text.len == 0 or text.len > sealed_len_max or nonce.len != nonce_len) {
        return null;
    }

    const size = base64.Decoder.calcSizeForSlice(text) catch return null;
    const sealed = try arena.alloc(u8, size);

    base64.Decoder.decode(sealed, text) catch return null;

    var buffer: [64]u8 = undefined;
    const opened = try secrets.open(arena, key, bound_of(&buffer, provider), sealed) orelse {
        return null;
    };
    // JSON at the edge: the `state` the provider sent back through the browser, opened.
    const note = std.json.parseFromSliceLeaky(Note, arena, opened, .{
        .allocate = .alloc_always,
    }) catch return null;
    const fresh = now_ms < note.expires_at_ms and note.expires_at_ms <= now_ms + lasting_ms;
    const same_browser = note.nonce.len == nonce_len and
        std.crypto.timing_safe.eql(
            [nonce_len]u8,
            note.nonce[0..nonce_len].*,
            nonce[0..nonce_len].*,
        );

    if (!fresh or !same_browser or !relay.valid_return(note.return_url)) {
        return null;
    }

    return note;
}

/// A fresh nonce for the browser's cookie.
pub fn fresh_nonce(io: std.Io, out: *[nonce_len]u8) []const u8 {
    std.debug.assert(nonce_len == 32);
    std.debug.assert(out.len == nonce_len);

    var bytes: [nonce_len / 2]u8 = undefined;

    io.random(&bytes);

    return std.fmt.bufPrint(out, "{x}", .{&bytes}) catch unreachable;
}

test "a relay's state opens only as sealed, for its provider, in time, in its browser" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const key: secrets.Key = @splat(7);
    var nonce_buffer: [nonce_len]u8 = undefined;
    const nonce = fresh_nonce(io, &nonce_buffer);
    const note: Note = .{
        .return_url = "https://shop.example/auth/booking/google/back",
        .state = "site-state",
        .nonce = nonce,
        .expires_at_ms = 1_000 + lasting_ms,
    };
    const text = try seal(arena, io, key, "google", note);

    const opened = (try open(arena, key, "google", text, nonce, 1_000)).?;
    try std.testing.expectEqualStrings("site-state", opened.state);
    try std.testing.expectEqualStrings(note.return_url, opened.return_url);

    try std.testing.expect(try open(arena, key, "github", text, nonce, 1_000) == null);
    try std.testing.expect(try open(arena, key, "google", text, nonce, 2_000 + lasting_ms) ==
        null);

    var other_browser: [nonce_len]u8 = undefined;
    const other_nonce = fresh_nonce(io, &other_browser);

    try std.testing.expect(try open(arena, key, "google", text, other_nonce, 1_000) == null);

    const other_key: secrets.Key = @splat(8);
    try std.testing.expect(try open(arena, other_key, "google", text, nonce, 1_000) == null);

    const changed = try arena.dupe(u8, text);
    changed[changed.len / 2] = if (changed[changed.len / 2] == 'A') 'B' else 'A';
    try std.testing.expect(try open(arena, key, "google", changed, nonce, 1_000) == null);
    try std.testing.expect(try open(arena, key, "google", "", nonce, 1_000) == null);
}
