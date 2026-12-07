//! A recovery code as a holder of the project's key: one `recovery <salt> <wrapped> <added_at>`
//! line in an encrypted `secret.key`, the key wrapped by a key derived from the code. Made
//! when the key is first encrypted and shown once; made again (the old one stops opening)
//! while the key is open; used to open the key when no passkey can.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const site_key = @import("../site_key.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const secrets = model.secrets;
const recovery_code = model.recovery_code;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

const kind = "recovery";
const label = "publr site key recovery v1";
const salt_bytes: u32 = 16;
const wrapped_bytes: u32 = secrets.sealed_overhead + secrets.key_bytes;

pub const Recovery = struct {
    /// hex
    salt: []const u8,
    /// The project's key encrypted by the code's key, hex.
    wrapped: []const u8,
    /// When it was made, ms since the epoch; 0 when not known.
    added_at: i64 = 0,
};

const not_opened: sdk.operation.Failure = .{
    .name = "NotOpened",
    .status = 403,
    .message = "That recovery code does not open the site's key",
};

const no_code: sdk.operation.Failure = .{
    .name = "NoRecoveryCode",
    .status = 409,
    .message = "secret.key has no recovery code: open it with a passkey",
};

/// The recovery code's line in `secret.key`; null when it has none.
pub fn of(ctx: *Ctx, database_dir: []const u8) Error!?Recovery {
    std.debug.assert(database_dir.len > 0);

    const text = try site_key.file_text(ctx, database_dir) orelse return null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');

    while (lines.next()) |line| {
        var parts = std.mem.tokenizeScalar(u8, line, ' ');

        if (!std.mem.eql(u8, parts.next() orelse "", kind)) {
            continue;
        }

        return .{
            .salt = parts.next() orelse return null,
            .wrapped = parts.next() orelse return null,
            .added_at = std.fmt.parseInt(i64, parts.next() orelse "0", 10) catch 0,
        };
    }

    return null;
}

/// A new recovery code for `key`, replacing any: written into an encrypted `secret.key`
/// once it is checked to open `key`, and answered to be shown once. Never kept anywhere.
pub fn make(ctx: *Ctx, database_dir: []const u8, key: secrets.Key) Error!recovery_code.Text {
    std.debug.assert(database_dir.len > 0);
    std.debug.assert(key.len == secrets.key_bytes);

    var code: recovery_code.Bytes = undefined;
    var salt: [salt_bytes]u8 = undefined;

    ctx.io.random(&code);
    ctx.io.random(&salt);

    const wrapped = secrets.seal_bound(ctx.arena, ctx.io, key_of(code, &salt), label, &key) catch {
        return error.OutOfMemory;
    };
    const salt_hex = std.fmt.bytesToHex(salt, .lower);
    const wrapped_hex = std.fmt.bytesToHex(wrapped[0..wrapped_bytes].*, .lower);
    const made: Recovery = .{
        .salt = &salt_hex,
        .wrapped = &wrapped_hex,
        .added_at = ctx.now_ms,
    };

    // Checked before the file changes: the code must open the key it was made for.
    const back = try unwrap(ctx, made, code) orelse return error.Unavailable;

    if (!std.mem.eql(u8, &back, &key)) {
        return error.Unavailable;
    }

    var text: std.ArrayList(u8) = .empty;

    try text.appendSlice(ctx.arena, try site_key.other_lines(ctx, database_dir, kind));

    if (text.items.len == 0) {
        return error.Invalid;
    }

    try text.print(ctx.arena, "{s} {s} {s} {d}\n", .{
        kind,
        made.salt,
        made.wrapped,
        made.added_at,
    });
    try site_key.write_file(ctx, database_dir, text.items);

    return recovery_code.text_of(code);
}

/// The project's key the recovery code `typed` opens; refused when it opens none.
pub fn open(ctx: *Ctx, database_dir: []const u8, typed: []const u8) Error!secrets.Key {
    std.debug.assert(database_dir.len > 0);

    const kept = try of(ctx, database_dir) orelse return ctx.fail(no_code);
    const code = recovery_code.bytes_of(typed) orelse return ctx.fail(not_opened);

    return try unwrap(ctx, kept, code) orelse return ctx.fail(not_opened);
}

fn unwrap(ctx: *Ctx, kept: Recovery, code: recovery_code.Bytes) Error!?secrets.Key {
    std.debug.assert(code.len == recovery_code.bytes_len);

    var salt: [salt_bytes]u8 = undefined;
    var wrapped: [wrapped_bytes]u8 = undefined;

    if (kept.salt.len != salt.len * 2 or kept.wrapped.len != wrapped.len * 2) {
        return null;
    }

    _ = std.fmt.hexToBytes(&salt, kept.salt) catch return null;
    _ = std.fmt.hexToBytes(&wrapped, kept.wrapped) catch return null;

    const opened = secrets.open(ctx.arena, key_of(code, &salt), label, &wrapped) catch {
        return error.OutOfMemory;
    };
    const plain = opened orelse return null;

    if (plain.len != secrets.key_bytes) {
        return null;
    }

    return plain[0..secrets.key_bytes].*;
}

/// The code's key: 160 random bits need no slow hashing, only a salted derivation.
fn key_of(code: recovery_code.Bytes, salt: []const u8) secrets.Key {
    std.debug.assert(salt.len == salt_bytes);

    var key: secrets.Key = undefined;

    Hkdf.expand(&key, label, Hkdf.extract(salt, &code));

    return key;
}

test "a recovery code opens the key it was made for, and nothing else does" {
    const key: secrets.Key = @splat(42);
    const code: recovery_code.Bytes = @splat(9);
    const salt: [salt_bytes]u8 = @splat(3);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const code_key = key_of(code, &salt);
    const wrapped = try secrets.seal_bound(arena, std.testing.io, code_key, label, &key);

    const back = (try secrets.open(arena, code_key, label, wrapped)).?;

    try std.testing.expectEqualSlices(u8, &key, back);

    const other: recovery_code.Bytes = @splat(10);
    const other_salt: [salt_bytes]u8 = @splat(4);

    try std.testing.expect(try secrets.open(arena, key_of(other, &salt), label, wrapped) == null);
    const salted = key_of(code, &other_salt);

    try std.testing.expect(try secrets.open(arena, salted, label, wrapped) == null);
}

test "secret.key keeps its passkeys as a recovery code is made, and the newest code alone opens" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    const dir = try std.fs.path.join(system.arena, &.{ ".zig-cache", "tmp", &scratch.sub_path });
    const key: secrets.Key = @splat(42);
    const passkey_line = "passkey cred salt wrapped 1\n";

    try site_key.write_file(&system, dir, passkey_line);
    try std.testing.expect(try of(&system, dir) == null);
    try std.testing.expectError(error.Failed, open(&system, dir, "0000"));

    const first = try make(&system, dir, key);

    try std.testing.expectEqualSlices(u8, &key, &(try open(&system, dir, &first)));
    try std.testing.expectEqualStrings(passkey_line, try site_key.other_lines(&system, dir, kind));
    const written = (try site_key.file_text(&system, dir)).?;

    try std.testing.expect(std.mem.indexOf(u8, written, &first) == null);

    const second = try make(&system, dir, key);

    try std.testing.expectEqualSlices(u8, &key, &(try open(&system, dir, &second)));
    try std.testing.expectError(error.Failed, open(&system, dir, &first));
    try std.testing.expectError(error.Failed, open(&system, dir, "not a code"));
    const rewritten = (try site_key.file_text(&system, dir)).?;

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rewritten, kind));
}
