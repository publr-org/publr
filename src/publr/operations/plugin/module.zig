//! `plugin.module`: an installed plugin's module, the bytes this site runs, for a build
//! elsewhere that builds against it (`plugin build --with <name>.wasm`).
const operation = @import("../../operation.zig");

/// The most one answer carries, before base64: a larger module comes in more pieces.
pub const piece_bytes_max: u32 = 8 << 20;

pub const Module = struct {
    pub const name = "plugin.module";
    pub const description = "Read an installed plugin's module, the bytes this site runs";
    pub const details =
        \\The installed version's `.wasm`, as the site keeps it, base64 in `data`: what
        \\`publr plugin build --with <name>.wasm` takes to build a plugin that depends on it
        \\where it is not installed. Up to 8 MiB a piece: with `more`, ask again from
        \\`offset` plus the piece's length until `more` is false. Not found for a plugin
        \\built into this Publr (a build has it already) and for one not installed.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        name: []const u8,
        offset: u64 = 0,
    };
    pub const Out = struct {
        name: []const u8,
        version: []const u8,
        /// The whole module's length in bytes.
        size: u64,
        offset: u64,
        data: []const u8,
        more: bool = false,
    };
    pub const example: In = .{
        .name = "greeter",
    };
    pub const example_out: Out = .{
        .name = "greeter",
        .version = "0.1.0",
        .size = 4,
        .offset = 0,
        .data = "AGFzbQ==",
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "The installed plugin's name",
        .offset = "Where the piece starts: 0, then the bytes read so far",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .name = "The plugin's name",
        .version = "The installed version",
        .size = "The whole module's length in bytes",
        .offset = "Where this piece starts",
        .data = "The piece, base64",
        .more = "Whether more of the module follows this piece",
    };
};
