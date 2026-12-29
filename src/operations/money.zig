const std = @import("std");
const sdk = @import("../sdk.zig");
const site_currencies = @import("../sdk/site_currencies.zig");
const model_money = @import("../model/money.zig");
const currency = @import("../model/currency.zig");
const public = @import("../publr/operations/money.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

pub const Text = struct {
    pub const shape = public.Text;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(model_money.format_len_max > 0);

        return .{
            .text = try written(ctx, try site_currencies.of(ctx), in.amount, in.plain),
        };
    }
};

/// `amounts` as the site's currencies `listed` write it; empty for no amount.
fn written(
    ctx: *Ctx,
    listed: []const model_money.Entry,
    amounts: Amounts,
    plain: bool,
) Error![]const u8 {
    std.debug.assert(listed.len <= site_currencies.currencies_max);

    const shown = try chosen(ctx, amounts, listed) orelse return "";
    var buffer: [128]u8 = undefined;
    const digits: u8 = if (currency.find(shown.code)) |found| found.digits else 2;
    const text = if (plain)
        model_money.format_minor(&buffer, shown.amount, digits)
    else
        site_currencies.written(ctx, &buffer, listed, shown.code, shown.amount);

    std.debug.assert(text.len > 0);

    return ctx.arena.dupe(u8, text);
}

pub const Texts = struct {
    pub const shape = public.Texts;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;
    pub const amounts_max = shape.amounts_max;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(model_money.format_len_max > 0);

        if (in.amounts.len > amounts_max) {
            return error.Invalid;
        }

        const texts = ctx.arena.alloc([]const u8, in.amounts.len) catch return error.OutOfMemory;
        // The site's currencies are asked for once, however many amounts are written.
        const listed = try site_currencies.of(ctx);

        for (in.amounts, texts) |amount, *text| {
            text.* = try written(ctx, listed, amount, in.plain);
        }

        std.debug.assert(texts.len == in.amounts.len);

        return .{
            .texts = texts,
        };
    }
};

const Amounts = @import("../publr/money.zig").Money;

const Shown = struct {
    amount: i64,
    code: []const u8,
};

/// The currency the amount is written in, as pages choose it (`site_currencies.shown`); null
/// for an amount with none, or in a currency that is not one.
fn chosen(ctx: *Ctx, amounts: Amounts, listed: []const model_money.Entry) Error!?Shown {
    std.debug.assert(listed.len <= site_currencies.currencies_max);

    const held = ctx.arena.alloc([]const u8, amounts.amounts.len) catch {
        return error.OutOfMemory;
    };

    for (amounts.amounts, held) |amount, *code| {
        code.* = amount.currency;
    }

    const code = site_currencies.shown(listed, null, held) orelse return null;
    const amount = amounts.get(code) orelse return null;

    std.debug.assert(code.len > 0);

    return .{
        .amount = amount,
        .code = code,
    };
}

pub const Main = struct {
    pub const shape = public.Main;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, _: *const Grant) Error!Out {
        const listed = try site_currencies.of(ctx);

        std.debug.assert(listed.len <= site_currencies.currencies_max);

        if (listed.len == 0) {
            return .{
                .currency = "",
                .example = "",
            };
        }

        var buffer: [128]u8 = undefined;
        const digits: u8 = if (currency.find(listed[0].code)) |found| found.digits else 2;
        const amount = std.math.powi(i64, 10, digits) catch 1;
        const code = listed[0].code;
        const example_text = site_currencies.written(ctx, &buffer, listed, code, 1234 * amount);

        return .{
            .currency = listed[0].code,
            .example = try ctx.arena.dupe(u8, example_text),
        };
    }
};

pub const Read = struct {
    pub const shape = public.Read;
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

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(in.text.len <= 1 << 20);

        const listed = try site_currencies.of(ctx);
        const main = if (listed.len > 0) listed[0].code else return error.Invalid;
        const digits: u8 = if (currency.find(main)) |found| found.digits else 2;
        var dotted: [32]u8 = undefined;

        if (in.text.len > dotted.len) {
            return error.Invalid;
        }

        for (in.text, 0..) |byte, index| {
            dotted[index] = if (byte == ',') '.' else byte;
        }

        const amount = model_money.parse_decimal(dotted[0..in.text.len], digits) orelse {
            return error.Invalid;
        };
        return .{
            .amount = try Amounts.of(ctx.arena, main, amount),
        };
    }
};

pub const operations = [_]type{ Text, Texts, Main, Read };

test "money.text writes the amount's currency with its sign when the site lists none" {
    const TestSDK = sdk.SDK(.{
        .operations = &operations,
    });
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const out = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{
            .amounts = &.{.{
                .currency = "GBP",
                .minor = 123456,
            }},
        },
    });
    const none = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{},
    });

    try std.testing.expectEqualStrings("£1,234.56", out.text);
    try std.testing.expectEqualStrings("", none.text);
}

test "money.text writes in the page's language: separators and where the symbol goes" {
    const TestSDK = sdk.SDK(.{
        .operations = &operations,
    });
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.anonymous);
    ctx.address_code = "pl";

    const euros = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{
            .amounts = &.{.{
                .currency = "EUR",
                .minor = 650,
            }},
        },
    });
    const yen = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{
            .amounts = &.{.{
                .currency = "JPY",
                .minor = 12000,
            }},
        },
    });

    try std.testing.expectEqualStrings("6,50" ++ model_money.no_break ++ "€", euros.text);
    // CLDR's Polish writes the yen by its code.
    try std.testing.expectEqualStrings(
        "12" ++ model_money.no_break ++ "000" ++ model_money.no_break ++ "JPY",
        yen.text,
    );

    const zloty: Amounts = .{
        .amounts = &.{.{
            .currency = "PLN",
            .minor = 2900,
        }},
    };
    const polish = try TestSDK.dispatch(&ctx, Text, .{
        .amount = zloty,
    });
    // CLDR's Polish groups an amount from 5 digits: `1234,56 zł`, `12 345,67 zł`.
    const four = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{
            .amounts = &.{.{
                .currency = "PLN",
                .minor = 123456,
            }},
        },
    });

    try std.testing.expectEqualStrings(
        "1234,56" ++ model_money.no_break ++ "zł",
        four.text,
    );

    ctx.address_code = "en";

    const english = try TestSDK.dispatch(&ctx, Text, .{
        .amount = zloty,
    });

    // `zł` only in Polish: an English page writes the code, as CLDR has it.
    try std.testing.expectEqualStrings("29,00" ++ model_money.no_break ++ "zł", polish.text);
    try std.testing.expectEqualStrings("PLN" ++ model_money.no_break ++ "29.00", english.text);
}

test "money.text and money.main answer a visitor nobody knows" {
    const TestSDK = sdk.SDK(.{
        .operations = &operations,
    });
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.anonymous);
    const out = try TestSDK.dispatch(&ctx, Text, .{
        .amount = .{
            .amounts = &.{.{
                .currency = "GBP",
                .minor = 995,
            }},
        },
    });
    const main = try TestSDK.dispatch(&ctx, Main, .{});

    try std.testing.expectEqualStrings("£9.95", out.text);
    try std.testing.expectEqualStrings("", main.currency);
    // Reading what someone typed stays with signed-in callers.
    try std.testing.expectError(error.Denied, TestSDK.dispatch(&ctx, Read, .{
        .text = "9.95",
    }));
}

test "a plugin names the money operations by their public shapes" {
    const registry = @import("../server/registry.zig");

    inline for (operations) |Operation| {
        try std.testing.expect(registry.SDK.bound(Operation.shape) == Operation);
        try std.testing.expect(registry.SDK.bound(Operation) == Operation);
    }
}

test {
    _ = @import("../sdk/site_currencies_tests.zig");
}
