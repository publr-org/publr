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

    const key = try vault.key_of(ctx, .{
        .name = name,
    }, .read) orelse return error.Sealed;
    const opened = try sealed_file.open(ctx.arena, key, sealed);

    return opened.bytes;
}
