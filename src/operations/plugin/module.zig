//! `plugin.module`: an installed plugin's module, the bytes this site runs, a piece at a
//! time, for a build elsewhere that builds against it.
const std = @import("std");
const public = @import("../../publr/operations/plugin/module.zig");
const model = @import("../../model.zig");
const sdk = @import("../../sdk.zig");
const state = @import("state.zig");
const lifecycle = @import("lifecycle.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

/// The most one answer carries, before base64. A piece is read from the file alone and
/// answered within one request's working memory: the piece, its base64 and that written out
/// as JSON (twice when a command beside the server asked for it) take about five times it,
/// so a sixteenth of the request's memory leaves room for the rest of the request.
pub const piece_bytes_max: u32 = model.limits.request_arena_bytes / 16;

comptime {
    std.debug.assert(piece_bytes_max >= 256 << 10);
}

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
        const sandboxed = try lifecycle.sandboxed(ctx);
        const piece = try sandboxed.module(ctx.arena, decoded.row.hash, in.offset, piece_bytes_max);
        const encoder = std.base64.standard.Encoder;
        const data = try ctx.arena.alloc(u8, encoder.calcSize(piece.bytes.len));

        std.debug.assert(piece.bytes.len <= piece_bytes_max);
        std.debug.assert(in.offset + piece.bytes.len <= piece.size);

        return .{
            .name = decoded.row.name,
            .version = decoded.row.version,
            .size = piece.size,
            .offset = in.offset,
            .data = encoder.encode(data, piece.bytes),
            .more = in.offset + piece.bytes.len < piece.size,
        };
    }
};
