//! `Publr.build.money(price)` and `money(price, "EUR")`: an amount written the way the site
//! says its currency is written (`money.currencies`), else with the currency's sign and the
//! page language's separators (`¥12,000`, `6,50 €` on a Polish page).
//! A page that writes one depends on the currencies, and is rebuilt when they change.

const std = @import("std");
const model = @import("../../model.zig");
const currencies = @import("../../sdk/site_currencies.zig");
const Context = @import("context.zig").Context;
const SdkCtx = @import("../../sdk.zig").Ctx;

/// The currency a field holding `held` (its currencies, in order) is written in, as
/// `money.text` chooses it: the one named if the site takes it, else the site's default when
/// the field holds it, else the field's first. Null when none fits.
pub fn code(ctx: *const Context, wanted: ?[]const u8, held: []const []const u8) !?[]const u8 {
    std.debug.assert(wanted == null or wanted.?.len > 0);

    const listed = try listed_of(ctx);

    return currencies.shown(listed, wanted, held);
}

/// `amount` in `currency`'s minor units as the site writes it: `£9.25`, `6,50 €` on a
/// Polish page, also in a currency the site does not describe.
pub fn write(ctx: *const Context, amount: i64, currency: []const u8) ![]const u8 {
    std.debug.assert(currency.len > 0);

    var sdk_ctx = ctx.sdk_context();
    const listed = try listed_in(ctx, &sdk_ctx);
    const entry = currencies.written(&sdk_ctx, listed, currency);
    var buffer: [96]u8 = undefined;

    return ctx.arena.dupe(u8, model.money.format(&buffer, amount, entry));
}

fn listed_of(ctx: *const Context) ![]const model.money.Entry {
    var sdk_ctx = ctx.sdk_context();

    return listed_in(ctx, &sdk_ctx);
}

fn listed_in(ctx: *const Context, sdk_ctx: *SdkCtx) ![]const model.money.Entry {
    std.debug.assert(ctx.app.built_at >= 0);

    if (ctx.deps) |deps| {
        deps.record_key(currencies.dependency_key);
    }

    return currencies.of(sdk_ctx);
}
