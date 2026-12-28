//! An installed plugin whose module is not where this project keeps modules: it is listed and
//! does not run. Found by asking for the module itself, so a plugin not loaded yet, or
//! disabled, is found too; and the words that say what brings it back.
const std = @import("std");
const sdk = @import("../../sdk.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

/// Whether no file holds the module `hash`. A host that keeps no modules, or cannot read one
/// just now, says nothing is missing: what it cannot load it reports itself.
pub fn is(ctx: *Ctx, hash: []const u8) Error!bool {
    std.debug.assert(hash.len > 0);

    const host = ctx.sandboxed_plugins orelse return false;

    _ = host.module(ctx.arena, hash, 0, 1) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => true,
        // Dropped error: loading the plugin reports it (`problem`).
        else => false,
    };

    return false;
}

/// That `name`'s module is missing, and the command that brings it back: from the marketplace,
/// or built from the project's own source.
pub fn text(
    arena: std.mem.Allocator,
    name: []const u8,
    version: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(name.len > 0);

    return std.fmt.allocPrint(arena, "{s} {s}'s module is missing. Bring it back with " ++
        "`publr plugin install --name {s}`, or, for a plugin of your own, " ++
        "`publr plugin build --name {s}`.", .{ name, version, name, name });
}

test "a missing module's message names the plugin and both commands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const said = try text(arena_state.allocator(), "shop", "0.2.1");

    try std.testing.expect(std.mem.startsWith(u8, said, "shop 0.2.1's module is missing."));
    try std.testing.expect(std.mem.indexOf(u8, said, "plugin install --name shop`") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "plugin build --name shop`") != null);
}
