//! The currencies the site prices in, the default first: what a plugin answers through the
//! mod `money.currencies` (`publr.modify("money.currencies", …)`, the value
//! `{ "currencies": [...] }`). Money fields hold amounts in these only, pages write amounts
//! the way they say, and with none (nobody modifies it) any ISO 4217 currency is taken.

const std = @import("std");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
const registry = @import("../server/registry.zig");
const mods = @import("mods.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Entry = model.money.Entry;

pub const currencies_max: u32 = 32;
pub const mod_name = "money.currencies";
/// The key a page that formats money depends on: raised by `mod.changed` when the plugin
/// answering the mod says its currencies changed.
pub const dependency_key = "mod:" ++ mod_name;

/// The value the mod passes: empty until a plugin fills it.
pub const Applied = struct {
    currencies: []const Entry = &.{},
};

/// The site's currencies, the default first; empty when any is taken. An entry that is not
/// well formed, or a list past `currencies_max`, is left out: core writes amounts with them.
pub fn of(ctx: *Ctx) Error![]const Entry {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.site_currencies) |read| {
        return read;
    }

    if (!registry.SDK.modified(ctx, mod_name)) {
        return &.{};
    }

    // A typed value, held laid out through the modifiers: no text is written for it.
    const made = registry.SDK.modify_all(ctx, mod_name, Applied, &.{.{}}) catch |err| {
        return if (err == error.Invalid) &.{} else err;
    };

    if (made.len != 1) {
        return &.{};
    }

    const applied = made[0];
    // Kept for the rest of the call only in memory that lasts it. A call working in a
    // scratch given back item by item (a write of many records) asks again for the next.
    const lasting = ctx.kept_memory();
    const memory = lasting orelse ctx.arena;
    var kept: std.ArrayList(Entry) = .empty;

    for (applied.currencies) |entry| {
        if (kept.items.len == currencies_max) {
            break;
        }

        const well_formed = model.money.entry_problem(entry) == null;

        if (well_formed and entry_of(kept.items, entry.code) == null) {
            kept.append(memory, try copied(memory, entry)) catch return error.OutOfMemory;
        }
    }

    if (lasting != null) {
        ctx.site_currencies = kept.items;
    }

    return kept.items;
}

fn copied(memory: std.mem.Allocator, entry: Entry) error{OutOfMemory}!Entry {
    std.debug.assert(entry.code.len > 0);

    return .{
        .code = try memory.dupe(u8, entry.code),
        .symbol = try memory.dupe(u8, entry.symbol),
        .format = try memory.dupe(u8, entry.format),
        .decimal = try memory.dupe(u8, entry.decimal),
        .thousands = try memory.dupe(u8, entry.thousands),
    };
}

/// `amount` of `code`, in its minor units, as the site writes it: with the site's entry for
/// it when a plugin lists one, and what that leaves empty (or the whole of a currency
/// nobody lists) the way the call's language writes money (`language`), as CLDR has it.
pub fn written(
    ctx: *Ctx,
    buffer: []u8,
    listed: []const Entry,
    code: []const u8,
    amount: i64,
) []const u8 {
    std.debug.assert(listed.len <= currencies_max);
    std.debug.assert(code.len > 0);

    const entry = entry_of(listed, code) orelse Entry{
        .code = code,
    };

    return model.money.format(buffer, amount, entry, language(ctx));
}

/// The language money is written in: the page's (its address's), else the site's main
/// one, whoever reads it (staff see amounts as visitors do). Empty for English.
pub fn language(ctx: *Ctx) []const u8 {
    std.debug.assert(ctx.address_code.len <= 64);

    if (ctx.address_code.len > 0) {
        return ctx.address_code;
    }

    if (ctx.visitor_language) |known| {
        return known;
    }

    const user_language = @import("../operations/user/language.zig");
    // Dropped error: said; an amount is still written, the English way, rather than none.
    const read = user_language.visitor_speaks(ctx) catch |err| {
        std.log.warn("money: the site's language not read: {t}", .{err});
        return "";
    };

    ctx.visitor_language = read;

    return read;
}

/// The default currency, or one the site lists by its code; null when there is none.
pub fn entry_of(listed: []const Entry, code: ?[]const u8) ?Entry {
    std.debug.assert(listed.len <= currencies_max);

    const wanted = code orelse {
        return if (listed.len > 0) listed[0] else null;
    };

    for (listed) |entry| {
        if (std.mem.eql(u8, entry.code, wanted)) {
            return entry;
        }
    }

    return null;
}

/// Whether the site takes amounts in `code`.
pub fn takes(listed: []const Entry, code: []const u8) bool {
    std.debug.assert(listed.len <= currencies_max);
    std.debug.assert(code.len > 0);

    return listed.len == 0 or entry_of(listed, code) != null;
}

/// The currency an amount holding `held` (its currencies, in order) is written in, by
/// `money.text` and by a page's `money(price)` alike: `wanted` when named and the site takes
/// it; else the site's default when the amount holds it, else the amount's first. Only an ISO
/// 4217 currency is written, and until a plugin lists the site's currencies any is taken.
/// Null when none fits: an empty amount, or a named currency the site does not take.
pub fn shown(
    listed: []const Entry,
    wanted: ?[]const u8,
    held: []const []const u8,
) ?[]const u8 {
    std.debug.assert(listed.len <= currencies_max);

    if (wanted) |named| {
        const taken = named.len > 0 and model.currency.find(named) != null and
            takes(listed, named);

        return if (taken) named else null;
    }

    if (listed.len > 0) {
        for (held) |code| {
            if (std.mem.eql(u8, code, listed[0].code)) {
                return code;
            }
        }
    }

    if (held.len == 0 or model.currency.find(held[0]) == null) {
        return null;
    }

    std.debug.assert(held[0].len > 0);

    return held[0];
}

test "an amount is written in the named currency, the default, or its first" {
    const listed = [_]Entry{
        .{
            .code = "PLN",
        },
        .{
            .code = "EUR",
        },
    };
    const held = [_][]const u8{ "EUR", "PLN" };

    try std.testing.expectEqualStrings("PLN", shown(&listed, null, &held).?);
    try std.testing.expectEqualStrings("EUR", shown(&listed, "EUR", &held).?);
    try std.testing.expectEqual(null, shown(&listed, "GBP", &held));
    try std.testing.expectEqualStrings("EUR", shown(&.{}, null, &held).?);
    try std.testing.expectEqualStrings("GBP", shown(&.{}, "GBP", &held).?);
    try std.testing.expectEqual(null, shown(&.{}, "ABC", &held));
    try std.testing.expectEqual(null, shown(&.{}, null, &.{}));
    try std.testing.expectEqualStrings("EUR", shown(&listed, null, &.{"EUR"}).?);
}

/// Every money field, at the top or in a group or a repeater's items at any depth, holds
/// amounts in the site's currencies only (`money.currencies`); any when none are named. The
/// document is walked with a worklist, one entry per object it holds.
pub fn refuse_others(
    ctx: *Ctx,
    fields: []const model.field.Def,
    document: std.json.Value,
) Error!void {
    std.debug.assert(fields.len <= model.field.fields_max);

    const listed = try of(ctx);

    if (listed.len == 0 or document != .object) {
        return;
    }

    const Level = struct {
        fields: []const model.field.Def,
        object: std.json.ObjectMap,
    };
    var pending: std.ArrayList(Level) = .empty;

    pending.append(ctx.arena, .{
        .fields = fields,
        .object = document.object,
    }) catch {
        return error.OutOfMemory;
    };

    while (pending.pop()) |level| {
        for (level.fields) |field| {
            const value = level.object.get(field.name) orelse continue;

            if (model.field.is_money(field.kind) and value == .object) {
                try refuse_codes(ctx, listed, field.name, value.object);
            } else if (model.field.is_group(field.kind) and value == .object) {
                const inner: Level = .{
                    .fields = field.fields,
                    .object = value.object,
                };

                pending.append(ctx.arena, inner) catch return error.OutOfMemory;
            } else if (model.field.is_repeater(field.kind) and value == .array) {
                try push_items(ctx, &pending, field.fields, value.array.items);
            }
        }
    }
}

fn refuse_codes(
    ctx: *Ctx,
    listed: []const Entry,
    field_name: []const u8,
    amounts: std.json.ObjectMap,
) Error!void {
    std.debug.assert(listed.len <= currencies_max);
    std.debug.assert(field_name.len > 0);

    for (amounts.keys()) |code| {
        if (!takes(listed, code)) {
            return ctx.refuse(&.{.{
                .field = field_name,
                .message = try refusal(ctx, listed, code),
            }});
        }
    }
}

/// Why an amount is refused, naming its currency, the ones the site takes and the plugins
/// naming them: `PLN is not a currency this site prices in: it takes USD (named by orders)`.
fn refusal(ctx: *Ctx, listed: []const Entry, code: []const u8) Error![]const u8 {
    std.debug.assert(listed.len > 0);
    std.debug.assert(listed.len <= currencies_max);

    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    const out = &text.writer;
    const asked = code[0..@min(code.len, 16)];

    out.print("{s} is not a currency this site prices in: it takes ", .{asked}) catch
        return error.OutOfMemory;

    for (listed, 0..) |entry, index| {
        const separator = if (index == 0) "" else ", ";

        out.print("{s}{s}", .{ separator, entry.code }) catch return error.OutOfMemory;
    }

    var named: u32 = 0;

    for (try registry.SDK.modifiers(ctx)) |modifier| {
        if (!mods.matches(modifier.name, mod_name)) continue;

        const separator = if (named == 0) " (named by " else " and ";

        out.print("{s}{s}", .{ separator, modifier.plugin }) catch return error.OutOfMemory;
        named += 1;
    }

    if (named > 0) {
        out.writeAll(")") catch return error.OutOfMemory;
    }

    return text.written();
}

fn push_items(
    ctx: *Ctx,
    pending: anytype,
    fields: []const model.field.Def,
    items: []const std.json.Value,
) Error!void {
    std.debug.assert(items.len <= model.document.items_max);

    for (items) |item| {
        if (item == .object) {
            pending.append(ctx.arena, .{
                .fields = fields,
                .object = item.object,
            }) catch {
                return error.OutOfMemory;
            };
        }
    }
}

const records = @import("../operations/record.zig");
const content_types = @import("../operations/content_type.zig");

test "money: amounts per currency, any ISO 4217 one while no plugin names the site's" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    const definition =
        \\{"handle":"product","name":"Product","fields":[
        \\ {"name":"title","label":"Title","kind":"string","validation":{"required":true}},
        \\ {"name":"price","label":"Price","kind":"money"}]}
    ;
    _ = try registry.SDK.dispatch(&system, content_types.Create, .{
        .definition = try model.content_type.read(system.arena, definition),
    });

    const cheap = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "product",
        .document = .example_of("{\"title\":\"Cheap\",\"price\":{\"GBP\":850,\"JPY\":1500}}"),
    });
    const dear = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "product",
        .document = .example_of("{\"title\":\"Dear\",\"price\":{\"GBP\":2400}}"),
    });

    for ([_][]const u8{ cheap.id, dear.id }) |id| {
        _ = try registry.SDK.dispatch(&system, records.Publish, .{
            .id = id,
        });
    }

    const got = try registry.SDK.dispatch(&system, records.Get, .{
        .id = cheap.id,
    });
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "\"JPY\":1500",
        ) != null,
    );

    const found = try registry.SDK.dispatch(&system, records.List, .{
        .type = "product",
        .filter_field = "price.GBP",
        .filter_value = "850",
    });
    try std.testing.expectEqual(@as(usize, 1), found.records.len);

    const not_iso = registry.SDK.dispatch(&system, records.Create, .{
        .type = "product",
        .document = .example_of("{\"title\":\"Odd\",\"price\":{\"ABC\":1}}"),
    });
    try std.testing.expectError(error.Invalid, not_iso);

    try std.testing.expectEqual(0, (try of(&system)).len);
}
