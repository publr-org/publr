//! The project's key encrypted by passkeys. `secret.key` is always there: either the key in
//! clear (64 hex digits, opened on its own at every start) or the key encrypted, one line
//! per passkey, by what the passkey's PRF extension answers. Switching encrypts the file in
//! place. An encrypted key is opened by a passkey in the admin once after each start and
//! kept in the server's memory (`Ctx.opened_key`, owned by `publr serve`) until it stops.

const std = @import("std");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
pub const recovery = @import("site_key/recovery.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const secrets = model.secrets;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const base64 = std.base64.url_safe_no_pad;

pub const key_file = "secret.key";
pub const slots_max: u32 = 16;
pub const credential_id_len_max: u32 = 1024;
pub const prf_len: u32 = 32;
const file_bytes_max: u32 = 64 << 10;
const label = "publr site key slot v1";
const wrapped_bytes: u32 = secrets.sealed_overhead + secrets.key_bytes;

pub const Slot = struct {
    /// base64url, as the browser names the credential.
    credential_id: []const u8,
    /// base64url, the PRF input.
    salt: []const u8,
    /// The project's key encrypted by the slot's key, hex.
    wrapped: []const u8,
    /// When it was added, ms since the epoch; 0 when not known.
    added_at: i64 = 0,
};

pub const sealed: sdk.operation.Failure = .{
    .name = "Encrypted",
    .status = 503,
    .message = "Sensitive data is encrypted: reveal it with a passkey first",
};

const not_a_slot: sdk.operation.Failure = .{
    .name = "NotOpened",
    .status = 403,
    .message = "That passkey does not open the site's key",
};

const no_prf: sdk.operation.Failure = .{
    .name = "NoPrf",
    .status = 422,
    .message = "This passkey cannot open the key: it gave no answer to decrypt with",
};

const no_holder: sdk.operation.Failure = .{
    .name = "NoKeyHolder",
    .status = 409,
    .message = "Only the running server keeps the key decrypted: do this in the admin",
};

const last_passkey: sdk.operation.Failure = .{
    .name = "LastPasskey",
    .status = 409,
    .message = "This is the only passkey that opens secret.key. " ++
        "To stop using passkeys, stop encrypting secret.key instead.",
};

/// The key a passkey opened in this server; null when none has, or outside `publr serve`.
pub fn opened_key(ctx: *const Ctx) ?secrets.Key {
    std.debug.assert(ctx.now_ms >= 0);

    const holder = ctx.opened_key orelse return null;

    return holder.*;
}

/// The key forgotten, as at a start: sensitive data reads as encrypted again.
pub fn forget(ctx: *Ctx) void {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.opened_key) |holder| {
        holder.* = null;
    }
}

/// `secret.key` as it is; null when there is none.
pub fn file_text(ctx: *Ctx, database_dir: []const u8) Error!?[]const u8 {
    std.debug.assert(database_dir.len > 0);

    const path = try key_path(ctx, database_dir);
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const cwd = std.Io.Dir.cwd();

    return cwd.readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => error.Unavailable,
    };
}

/// The lines of an encrypted `secret.key` that are not `kind`, each with its newline: what
/// rewriting one kind of holder keeps of the others.
pub fn other_lines(ctx: *Ctx, database_dir: []const u8, kind: []const u8) Error![]const u8 {
    std.debug.assert(kind.len > 0);

    const text = try file_text(ctx, database_dir) orelse return "";
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');

    while (lines.next()) |line| {
        const first = std.mem.sliceTo(line, ' ');

        if (secrets.key_of(line) == null and !std.mem.eql(u8, first, kind)) {
            try kept.print(ctx.arena, "{s}\n", .{line});
        }
    }

    return kept.items;
}

/// The key opened, kept in this server's memory until it stops or is encrypted again.
pub fn keep(ctx: *Ctx, key: secrets.Key) Error!void {
    std.debug.assert(key.len == secrets.key_bytes);

    const holder = ctx.opened_key orelse return ctx.fail(no_holder);

    holder.* = key;
}

/// The slots, in the order they were added; empty for a key in clear or no file.
pub fn slots(ctx: *Ctx, database_dir: []const u8) Error![]const Slot {
    std.debug.assert(database_dir.len > 0);

    const text = try file_text(ctx, database_dir) orelse return &.{};
    var list: std.ArrayList(Slot) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');

    while (lines.next()) |line| {
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = parts.next() orelse continue;

        if (!std.mem.eql(u8, kind, "passkey")) {
            continue;
        }

        const slot: Slot = .{
            .credential_id = parts.next() orelse continue,
            .salt = parts.next() orelse continue,
            .wrapped = parts.next() orelse continue,
            .added_at = std.fmt.parseInt(i64, parts.next() orelse "0", 10) catch 0,
        };

        try list.append(ctx.arena, slot);
    }

    return list.items;
}

/// A passkey added as a slot: `key` wrapped by what the passkey answered for `salt`. The
/// first one encrypts `secret.key` in place; the key stays decrypted in memory meanwhile.
pub fn add(
    ctx: *Ctx,
    database_dir: []const u8,
    key: secrets.Key,
    credential_id: []const u8,
    salt: []const u8,
    prf: []const u8,
) Error!void {
    std.debug.assert(database_dir.len > 0);
    std.debug.assert(key.len == secrets.key_bytes);

    const valid = valid_text(credential_id) and valid_text(salt) and
        credential_id.len <= credential_id_len_max;

    if (!valid) {
        return error.Invalid;
    }

    const existing = try slots(ctx, database_dir);

    if (existing.len >= slots_max) {
        return error.Invalid;
    }

    const slot_key = try slot_key_of(ctx, credential_id, prf);
    const bound = try bound_of(ctx, credential_id);
    const wrapped = secrets.seal_bound(ctx.arena, ctx.io, slot_key, bound, &key) catch {
        return error.OutOfMemory;
    };
    const hex = std.fmt.bytesToHex(wrapped[0..wrapped_bytes].*, .lower);
    var text: std.ArrayList(u8) = .empty;

    for (existing) |slot| {
        if (!std.mem.eql(u8, slot.credential_id, credential_id)) {
            try write_slot(ctx, &text, slot);
        }
    }

    const made: Slot = .{
        .credential_id = credential_id,
        .salt = salt,
        .wrapped = &hex,
        .added_at = ctx.now_ms,
    };

    try write_slot(ctx, &text, made);

    // Checked before the file changes: the new slot must open the key it was made for, so a
    // key in clear is only ever replaced by one that opens.
    const back = try unwrap_slot(ctx, made, prf) orelse return error.Unavailable;

    if (!std.mem.eql(u8, &back, &key)) {
        return error.Unavailable;
    }

    try text.appendSlice(ctx.arena, try other_lines(ctx, database_dir, "passkey"));
    try keep(ctx, key);
    try write_file(ctx, database_dir, text.items);
}

/// The key a passkey's answer opens, kept in memory; refused when no slot opens.
pub fn open(
    ctx: *Ctx,
    database_dir: []const u8,
    credential_id: []const u8,
    prf: []const u8,
) Error!void {
    std.debug.assert(database_dir.len > 0);

    const key = try unwrap(ctx, database_dir, credential_id, prf) orelse {
        return ctx.fail(not_a_slot);
    };

    try keep(ctx, key);
}

/// One passkey no longer opens the key. Never the last one: with none left nothing would
/// open it, so the way out of the passkeys is decrypting `secret.key` (`decrypt_in_place`).
pub fn remove(ctx: *Ctx, database_dir: []const u8, credential_id: []const u8) Error!void {
    std.debug.assert(database_dir.len > 0);

    const existing = try slots(ctx, database_dir);
    var text: std.ArrayList(u8) = .empty;
    var kept: u32 = 0;

    for (existing) |slot| {
        if (!std.mem.eql(u8, slot.credential_id, credential_id)) {
            kept += 1;
            try write_slot(ctx, &text, slot);
        }
    }

    if (kept == existing.len) {
        return error.NotFound;
    }

    if (kept == 0) {
        return ctx.fail(last_passkey);
    }

    try text.appendSlice(ctx.arena, try other_lines(ctx, database_dir, "passkey"));
    try write_file(ctx, database_dir, text.items);
}

/// Back to the key in clear: `secret.key` rewritten from the key in memory, the passkeys
/// gone, so the site opens on its own again at every start.
pub fn decrypt_in_place(ctx: *Ctx, database_dir: []const u8) Error!void {
    std.debug.assert(database_dir.len > 0);

    const key = opened_key(ctx) orelse return ctx.fail(sealed);
    const hex = std.fmt.bytesToHex(key, .lower);

    try write_file(ctx, database_dir, &hex);
    forget(ctx);
}

fn write_slot(ctx: *Ctx, text: *std.ArrayList(u8), slot: Slot) Error!void {
    std.debug.assert(slot.credential_id.len > 0);

    try text.print(ctx.arena, "passkey {s} {s} {s} {d}\n", .{
        slot.credential_id,
        slot.salt,
        slot.wrapped,
        slot.added_at,
    });
}

fn unwrap(
    ctx: *Ctx,
    database_dir: []const u8,
    credential_id: []const u8,
    prf: []const u8,
) Error!?secrets.Key {
    std.debug.assert(database_dir.len > 0);

    for (try slots(ctx, database_dir)) |slot| {
        if (std.mem.eql(u8, slot.credential_id, credential_id)) {
            return unwrap_slot(ctx, slot, prf);
        }
    }

    return null;
}

fn unwrap_slot(ctx: *Ctx, slot: Slot, prf: []const u8) Error!?secrets.Key {
    std.debug.assert(slot.credential_id.len > 0);

    var wrapped: [wrapped_bytes]u8 = undefined;

    if (slot.wrapped.len != wrapped.len * 2) {
        return null;
    }

    _ = std.fmt.hexToBytes(&wrapped, slot.wrapped) catch return null;

    const slot_key = try slot_key_of(ctx, slot.credential_id, prf);
    const bound = try bound_of(ctx, slot.credential_id);
    const maybe = secrets.open(ctx.arena, slot_key, bound, &wrapped) catch return null;
    const plain = maybe orelse return null;

    if (plain.len != secrets.key_bytes) {
        return null;
    }

    return plain[0..secrets.key_bytes].*;
}

fn slot_key_of(ctx: *Ctx, credential_id: []const u8, prf: []const u8) Error!secrets.Key {
    std.debug.assert(credential_id.len > 0);

    if (prf.len != prf_len) {
        return ctx.fail(no_prf);
    }

    const prk = Hkdf.extract(label, prf);
    var key: secrets.Key = undefined;

    Hkdf.expand(&key, credential_id, prk);

    return key;
}

fn bound_of(ctx: *Ctx, credential_id: []const u8) Error![]const u8 {
    std.debug.assert(credential_id.len > 0);

    return std.mem.concat(ctx.arena, u8, &.{ label, " ", credential_id });
}

/// `secret.key` replaced whole by `text`, through a file beside it.
pub fn write_file(ctx: *Ctx, database_dir: []const u8, text: []const u8) Error!void {
    std.debug.assert(text.len > 0);

    const path = try key_path(ctx, database_dir);
    const temporary = try std.mem.concat(ctx.arena, u8, &.{ path, ".new" });
    const cwd = std.Io.Dir.cwd();

    {
        var file = cwd.createFile(ctx.io, temporary, .{
            .permissions = .fromMode(0o600),
        }) catch return error.Unavailable;
        defer file.close(ctx.io);

        file.writeStreamingAll(ctx.io, text) catch return error.Unavailable;
    }

    cwd.rename(temporary, cwd, path, ctx.io) catch return error.Unavailable;
}

fn key_path(ctx: *Ctx, database_dir: []const u8) Error![]const u8 {
    std.debug.assert(database_dir.len > 0);

    return std.fs.path.join(ctx.arena, &.{ database_dir, key_file }) catch error.OutOfMemory;
}

/// base64url text: what the browser sends for ids and salts.
fn valid_text(text: []const u8) bool {
    std.debug.assert(text.len <= file_bytes_max);

    if (text.len == 0) {
        return false;
    }

    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') {
            return false;
        }
    }

    return true;
}

/// Decodes base64url into `arena`; null when it is not.
pub fn decoded(arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
    std.debug.assert(text.len <= file_bytes_max);

    const size = base64.Decoder.calcSizeForSlice(text) catch return null;
    const out = arena.alloc(u8, size) catch return null;

    base64.Decoder.decode(out, text) catch return null;

    return out;
}

test "a slot opens with the passkey's answer alone" {
    const prf: [prf_len]u8 = @splat(7);
    const key: secrets.Key = @splat(42);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bound = label ++ " cred";

    const prk = Hkdf.extract(label, &prf);
    var slot_key: secrets.Key = undefined;
    Hkdf.expand(&slot_key, "cred", prk);

    const wrapped = try secrets.seal_bound(arena, std.testing.io, slot_key, bound, &key);
    const back = (try secrets.open(arena, slot_key, bound, wrapped)).?;
    try std.testing.expectEqualSlices(u8, &key, back);

    const other_prf: [prf_len]u8 = @splat(8);
    var other: secrets.Key = undefined;
    Hkdf.expand(&other, "cred", Hkdf.extract(label, &other_prf));
    try std.testing.expect((secrets.open(arena, other, bound, wrapped) catch null) == null);
}
