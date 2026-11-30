//! `plugin.module`: an installed plugin's module, the bytes this site runs, a piece at a
//! time, for a build elsewhere that builds against it.
const std = @import("std");
const public = @import("../../publr/operations/plugin/module.zig");
const sdk = @import("../../sdk.zig");
const state = @import("state.zig");
const lifecycle = @import("lifecycle.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

const piece_bytes_max = public.piece_bytes_max;

pub const Module = struct {
    pub const shape = public.Module;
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
        std.debug.assert(ctx.now_ms >= 0);

        const decoded = try state.load(ctx, in.name);
        const bytes = try (try lifecycle.sandboxed(ctx)).module(ctx.arena, decoded.row.hash);

        if (in.offset > bytes.len) {
            return error.Invalid;
        }

        // A module is at most 16 MiB, so where a piece starts fits in 32 bits.
        const from: u32 = @intCast(in.offset);
        const to: u32 = @intCast(@min(bytes.len, from + piece_bytes_max));
        const piece = bytes[from..to];
        const encoder = std.base64.standard.Encoder;
        const data = try ctx.arena.alloc(u8, encoder.calcSize(piece.len));

        std.debug.assert(to - from <= piece_bytes_max);

        return .{
            .name = decoded.row.name,
            .version = decoded.row.version,
            .size = bytes.len,
            .offset = in.offset,
            .data = encoder.encode(data, piece),
            .more = to < bytes.len,
        };
    }
};
