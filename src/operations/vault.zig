//! The vaults Publr opens on the server: each one's key, made the first time it is needed,
//! kept sealed with the project's key, and the files, secrets and tokens sealed with it.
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

/// `value` sealed in the system vault, bound to `bound` (a secret's name, a connection's
/// part): how secrets and connection tokens are kept.
pub fn seal_in_system(ctx: *Ctx, bound: []const u8, value: []const u8) Error![]const u8 {
    std.debug.assert(bound.len > 0);
    std.debug.assert(value.len <= secrets.value_len_max);

    const key = try key_of(ctx, vault_model.system, .make) orelse return ctx.fail(no_project_key);

    return secrets.seal_bound(ctx.arena, ctx.io, key, bound, value) catch error.OutOfMemory;
}

/// A value opened from the system vault. `resealed` is set when it was still sealed with
/// the project's key, as secrets were before they moved into the system vault: the same
/// value sealed in the system vault, for the caller to keep in its place.
pub const Opened = struct {
    value: []const u8,
    resealed: ?[]const u8 = null,
};

/// The value `sealed` holds, bound to `bound`; null when no key Publr holds opens it (the
/// project's key encrypted and not revealed, another key, or changed bytes).
pub fn open_in_system(ctx: *Ctx, bound: []const u8, sealed: []const u8) Error!?Opened {
    std.debug.assert(bound.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    if (try key_of(ctx, vault_model.system, .read)) |key| {
        const opened = secrets.open(ctx.arena, key, bound, sealed) catch {
            return error.OutOfMemory;
        };

        if (opened) |value| {
            return .{
                .value = value,
            };
        }
    }

    const project = try secret.key_of(ctx, .read) orelse return null;
    const opened = secrets.open(ctx.arena, project, bound, sealed) catch {
        return error.OutOfMemory;
    };
    const value = opened orelse return null;

    return .{
        .value = value,
        .resealed = try seal_in_system(ctx, bound, value),
    };
}

/// Whether the database holds anything sealed with a project's key: a vault's key, or a
/// secret kept from before secrets moved into the system vault.
pub fn holds_sealed(ctx: *Ctx) Error!bool {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(vault_model.name_len_max > 0);

    if (try store.vaults.first(ctx.db, ctx.arena) != null) {
        return true;
    }

    return try store.secrets.count(ctx.db) > 0;
}

/// Whether the project's key here opens what the database holds sealed: false when it holds
/// sealed data and the key is missing or another one (a database restored without its
/// `secret.key`). True when nothing is sealed yet, and while the key is encrypted and not
/// revealed, which is said on its own.
pub fn key_fits(ctx: *Ctx) Error!bool {
    std.debug.assert(ctx.now_ms >= 0);

    if (std.mem.eql(u8, try secret.key_source(ctx), "sealed")) {
        return true;
    }

    const project = try secret.key_of(ctx, .read) orelse return !try holds_sealed(ctx);

    if (try store.vaults.first(ctx.db, ctx.arena)) |kept| {
        const bound = try std.fmt.allocPrint(ctx.arena, "vault:{s}", .{kept.name});

        return try opens(ctx, project, bound, kept.sealed.bytes);
    }

    const named = try store.secrets.names_page(ctx.db, ctx.arena, 0, 1);

    if (named.len == 0) {
        return true;
    }

    const row = try store.secrets.get(ctx.db, ctx.arena, named[0].name) orelse return true;

    return try opens(ctx, project, row.name, row.sealed.bytes);
}

fn opens(ctx: *Ctx, key: secrets.Key, bound: []const u8, sealed: []const u8) Error!bool {
    std.debug.assert(bound.len > 0);

    const opened = secrets.open(ctx.arena, key, bound, sealed) catch return error.OutOfMemory;

    return opened != null;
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
    .message = "A vault's key does not open with the project's key: secret.key or " ++
        "PUBLR_SECRET_KEY is not the one this database was sealed with",
};
