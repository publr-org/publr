//! A file sealed in a site vault, opened for a reader `media.file` let in.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const vault = @import("../vault.zig");
const sealed_file = @import("../../model/sealed_file.zig");
const vault_model = @import("../../publr/model/vault.zig");

/// The bytes `sealed` holds, opened with the key of the site vault `name`.
pub fn open(ctx: *sdk.Ctx, name: []const u8, sealed: []const u8) ![]const u8 {
    std.debug.assert(vault_model.valid_name(name));
    std.debug.assert(sealed.len >= sealed_file.head_bytes);

    const opened = try sealed_file.open(ctx.arena, try key_of(ctx, name), sealed);

    return opened.bytes;
}

/// The key of the site vault `name`, which opens its files a piece at a time as they are
/// sent; error.Sealed when the site holds none.
pub fn key_of(ctx: *sdk.Ctx, name: []const u8) !sealed_file.Key {
    std.debug.assert(vault_model.valid_name(name));
    std.debug.assert(sealed_file.key_bytes == 32);

    return try vault.key_of(ctx, .{
        .name = name,
    }, .read) orelse error.Sealed;
}
