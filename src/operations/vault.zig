//! The vaults Publr opens on the server: each one's key, made the first time it is needed,
//! kept sealed with the project's key, and the files sealed with it.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const secrets = @import("../model/secrets.zig");
const sealed_file = @import("../model/sealed_file.zig");
const vault_model = @import("../publr/model/vault.zig");
const secret = @import("secret.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

pub const Vault = vault_model.Vault;

/// The key of `vault`, which Publr opens; made and kept the first time when `want` is
/// `.make`. Null when there is none yet and `want` is `.read`.
pub fn key_of(ctx: *Ctx, vault: Vault, want: secret.Want) Error!?sealed_file.Key {
    std.debug.assert(vault.encrypted == .at_rest);
    std.debug.assert(vault_model.valid_name(vault.name));

    const project = try secret.key_of(ctx, want) orelse {
        return if (want == .make) ctx.fail(no_project_key) else null;
    };
    const bound = try std.fmt.allocPrint(ctx.arena, "vault:{s}", .{vault.name});

    if (try store.vaults.sealed_key(ctx.db, ctx.arena, vault.name)) |sealed| {
        const opened = try secrets.open(ctx.arena, project, bound, sealed) orelse {
            return ctx.fail(unopened);
        };

        if (opened.len != sealed_file.key_bytes) {
            return ctx.fail(unopened);
        }

        return opened[0..sealed_file.key_bytes].*;
    }

    if (want == .read) {
        return null;
    }

    var key: sealed_file.Key = undefined;
    ctx.io.random(&key);

    const sealed = try secrets.seal_bound(ctx.arena, ctx.io, project, bound, &key);

    try store.vaults.put(ctx.db, vault.name, sealed, ctx.now_ms);

    return key;
}

/// The holder a file sealed for `key` names, as hex: how a file says which key opens it.
pub fn holder_hex(arena: std.mem.Allocator, key: sealed_file.Key) Error![]const u8 {
    std.debug.assert(sealed_file.holder_bytes == 16);
    std.debug.assert(key.len == sealed_file.key_bytes);

    const hex = std.fmt.bytesToHex(sealed_file.holder_of(key), .lower);

    return arena.dupe(u8, &hex) catch error.OutOfMemory;
}

const no_project_key: sdk.operation.Failure = .{
    .name = "Unavailable",
    .status = 503,
    .message = "There is nowhere to keep the project's key: set PUBLR_SECRET_KEY",
};

const unopened: sdk.operation.Failure = .{
    .name = "Sealed",
    .status = 500,
    .message = "A vault's key does not open with the project's key: was PUBLR_SECRET_KEY changed?",
};
