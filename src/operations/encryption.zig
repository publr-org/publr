//! `encryption.decrypt` and `encryption.encrypt`: whether the server holds the key that
//! decrypts sensitive data while `secret.key` is encrypted with passkeys (`site_key.zig`).
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/encryption.zig");
const secret_operations = @import("secret.zig");
const site_key = secret_operations.site_key;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

pub const operations = [_]type{ Decrypt, Encrypt };

const not_encrypted: sdk.operation.Failure = .{
    .name = "NotEncrypted",
    .status = 409,
    .message = "secret.key is not encrypted, so there is nothing to decrypt or encrypt",
};

pub const Decrypt = struct {
    pub const shape = public.Decrypt;
    pub const name = shape.name;
    pub const secret = shape.secret;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const state = try secret_operations.key_source(ctx);

        if (!std.mem.eql(u8, state, "sealed") and !std.mem.eql(u8, state, "opened")) {
            return ctx.fail(not_encrypted);
        }

        const dir = try secret_operations.key_dir(ctx) orelse return ctx.fail(not_encrypted);

        if (in.recovery_code.len > 0) {
            if (in.credential_id.len > 0 or in.prf.len > 0) {
                return error.Invalid;
            }

            try site_key.keep(ctx, try site_key.recovery.open(ctx, dir, in.recovery_code));

            return .{
                .decrypted = true,
            };
        }

        const prf = site_key.decoded(ctx.arena, in.prf) orelse return error.Invalid;

        try site_key.open(ctx, dir, in.credential_id, prf);

        return .{
            .decrypted = true,
        };
    }
};

pub const Encrypt = struct {
    pub const shape = public.Encrypt;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        _ = in;

        const state = try secret_operations.key_source(ctx);

        if (!std.mem.eql(u8, state, "opened") and !std.mem.eql(u8, state, "sealed")) {
            return ctx.fail(not_encrypted);
        }

        site_key.forget(ctx);

        return .{
            .encrypted = true,
        };
    }
};
