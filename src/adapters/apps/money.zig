//! `Publr.build.money(price)` and `money(price, "EUR")`: an amount written the way the site
//! says its currency is written (`money.currencies`), or with its code while no plugin says.
//! A page that writes one depends on the currencies, and is rebuilt when they change.

const std = @import("std");
const model = @import("../../model.zig");
const currencies = @import("../../sdk/site_currencies.zig");
const Context = @import("context.zig").Context;

/// The currency a field holding `held` (its currencies, in order) is written in, as
/// `money.text` chooses it: the one named if the site takes it, else the site's default when
/// the field holds it, else the field's first. Null when none fits.
pub fn code(ctx: *const Context, wanted: ?[]const u8, held: []const []const u8) !?[]const u8 {
    std.debug.assert(wanted == null or wanted.?.len > 0);

    const listed = try listed_of(ctx);

    return currencies.shown(listed, wanted, held);
}

/// `amount` in `currency`'s minor units as the site writes it: `£9.25`; with the code,
/// `EUR6.50`, in a currency the site does not describe (it lists none).
pub fn write(ctx: *const Context, amount: i64, currency: []const u8) ![]const u8 {
    std.debug.assert(currency.len > 0);

    const listed = try listed_of(ctx);
    const entry = currencies.entry_of(listed, currency) orelse model.money.Entry{
        .code = currency,
    };
    var buffer: [96]u8 = undefined;

    return ctx.arena.dupe(u8, model.money.format(&buffer, amount, entry));
}

fn listed_of(ctx: *const Context) ![]const model.money.Entry {
    std.debug.assert(ctx.app.built_at >= 0);

    if (ctx.deps) |deps| {
        deps.record_key(currencies.dependency_key);
    }

    var sdk_ctx = ctx.sdk_context();

    return currencies.of(&sdk_ctx);
}
