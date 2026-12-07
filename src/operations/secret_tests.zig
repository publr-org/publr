//! Secrets and connection tokens are kept in the system vault: sealed with its key, which the
//! project's key opens. A value still sealed with the project's key itself opens, and is
//! sealed in the system vault the first time it is read.
const std = @import("std");
const sdk = @import("../sdk.zig");
const registry = @import("../server/registry.zig");
const store = @import("../store.zig");
const secrets = @import("../model/secrets.zig");
const secret = @import("secret.zig");
const connection = @import("connection.zig");
const vault = @import("vault.zig");
const system_vault = @import("../publr/model/vault.zig").system;

const SDK = registry.SDK;

const Environment = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

const key_hex = "77777777777777777777777777777777" ++ "77777777777777777777777777777777";

/// The value kept under `name`, as the table holds it.
fn kept(ctx: *sdk.Ctx, name: []const u8) !store.secrets.Secret {
    std.debug.assert(name.len > 0);

    return try store.secrets.get(ctx.db, ctx.arena, name) orelse error.TestUnexpectedResult;
}

/// What `sealed` holds under `key`; null when that key does not open it.
fn opened(ctx: *sdk.Ctx, key: secrets.Key, bound: []const u8, sealed: []const u8) !?[]const u8 {
    std.debug.assert(bound.len > 0);

    return secrets.open(ctx.arena, key, bound, sealed);
}

/// The secret's value as a request leaving the project gets it.
fn value(ctx: *sdk.Ctx, name: []const u8) ![]const u8 {
    std.debug.assert(name.len > 0);

    return try secret.value_of(ctx, name) orelse error.TestUnexpectedResult;
}

test "a secret is kept in the system vault, and one sealed with the project's key moves in" {
    // The project's key from the environment: the test database has no folder to keep it in.
    try std.testing.expectEqual(@as(c_int, 0), Environment.setenv(secret.key_variable, key_hex, 1));
    defer _ = Environment.unsetenv(secret.key_variable);

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);

    const project = (try secret.key_of(&system, .read)).?;

    _ = try SDK.dispatch(&system, secret.Set, .{
        .name = "STOCKS_API_KEY",
        .value = "sk-new",
    });

    const set = try kept(&system, "STOCKS_API_KEY");
    const vault_key = (try vault.key_of(&system, system_vault, .read)).?;

    try std.testing.expect(std.mem.indexOf(u8, set.sealed.bytes, "sk-new") == null);
    const stocks = set.sealed.bytes;

    try std.testing.expect(try opened(&system, project, "STOCKS_API_KEY", stocks) == null);
    try std.testing.expectEqualStrings("sk-new", try value(&system, "STOCKS_API_KEY"));

    // Kept before secrets moved into the system vault.
    const old = try secrets.seal_bound(system.arena, system.io, project, "OLD_API_KEY", "sk-old");

    try store.secrets.put(system.db, "OLD_API_KEY", old, 5);
    try std.testing.expectEqualStrings("sk-old", try value(&system, "OLD_API_KEY"));

    const moved = try kept(&system, "OLD_API_KEY");

    try std.testing.expectEqual(@as(i64, 5), moved.updated_at);
    try std.testing.expect(try opened(&system, project, "OLD_API_KEY", moved.sealed.bytes) == null);
    try std.testing.expectEqualStrings(
        "sk-old",
        (try secrets.open(system.arena, vault_key, "OLD_API_KEY", moved.sealed.bytes)).?,
    );
    try std.testing.expectEqualStrings("sk-old", try value(&system, "OLD_API_KEY"));

    // Sealed under a key Publr does not hold: never opened, never moved.
    const other = secrets.key_of(&@as([64]u8, @splat('1'))).?;
    const foreign = try secrets.seal_bound(system.arena, system.io, other, "LOST_KEY", "sk-lost");

    try store.secrets.put(system.db, "LOST_KEY", foreign, 6);
    try std.testing.expect(try secret.value_of(&system, "LOST_KEY") == null);
    try std.testing.expectEqualSlices(u8, foreign, (try kept(&system, "LOST_KEY")).sealed.bytes);
}

test "a connection's token sealed with the project's key moves into the system vault" {
    try std.testing.expectEqual(@as(c_int, 0), Environment.setenv(secret.key_variable, key_hex, 1));
    defer _ = Environment.unsetenv(secret.key_variable);

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);

    const project = (try secret.key_of(&system, .read)).?;
    const declared: secrets.Declared = .{
        .name = "CALENDAR_TOKEN",
        .label = "Calendar",
        .connection = .{
            .name = "google",
        },
    };
    const bound = "calendar/CALENDAR_TOKEN/access";
    const old = try secrets.seal_bound(system.arena, system.io, project, bound, "tok-1");

    try store.connections.begin(system.db, "calendar", "google", "waiting", "", 1);
    try store.connections.connected(system.db, "calendar", "google", .{
        .access = old,
        .refresh = "",
        .expires_at = 0,
    }, 2);
    try std.testing.expectEqualStrings(
        "tok-1",
        (try connection.token_of(&system, "calendar", &declared)).?,
    );

    const row = (try store.connections.get(system.db, system.arena, "calendar", "google")).?;
    const vault_key = (try vault.key_of(&system, system_vault, .read)).?;

    try std.testing.expect(try opened(&system, project, bound, row.access.bytes) == null);
    try std.testing.expectEqualStrings(
        "tok-1",
        (try secrets.open(system.arena, vault_key, bound, row.access.bytes)).?,
    );
    try std.testing.expectEqual(@as(i64, 2), row.updated_at);
}

test "a database whose sealed data the key here does not open says so" {
    try std.testing.expectEqual(@as(c_int, 0), Environment.setenv(secret.key_variable, key_hex, 1));
    defer _ = Environment.unsetenv(secret.key_variable);

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try std.testing.expect(try vault.key_fits(&system));
    try std.testing.expect(!try vault.holds_sealed(&system));

    _ = try SDK.dispatch(&system, secret.Set, .{
        .name = "STOCKS_API_KEY",
        .value = "sk-new",
    });
    try std.testing.expect(try vault.key_fits(&system));
    try std.testing.expect((try SDK.dispatch(&system, secret.List, .{})).key_fits);

    // Another key: the system vault's key no longer opens, and nothing reads as unset.
    const other_hex = "88888888888888888888888888888888" ++ "88888888888888888888888888888888";

    const other_set = Environment.setenv(secret.key_variable, other_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), other_set);
    try std.testing.expect(!try vault.key_fits(&system));
    try std.testing.expect(!(try SDK.dispatch(&system, secret.List, .{})).key_fits);
    try std.testing.expectError(error.Failed, secret.value_of(&system, "STOCKS_API_KEY"));

    // No key at all, with sealed data kept.
    try std.testing.expectEqual(@as(c_int, 0), Environment.unsetenv(secret.key_variable));
    try std.testing.expect(!try vault.key_fits(&system));
}
