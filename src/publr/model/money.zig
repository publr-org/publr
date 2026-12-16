//! Amounts in minor units and the site's currencies: how one is written for people and
//! read back from what they type.

const std = @import("std");
const currency = @import("currency.zig");

/// A currency as the site shows it: `{ code: "GBP", symbol: "£", format: "{symbol}{amount}" }`,
/// or for euros in France `{ code: "EUR", symbol: "€", format: "{amount} {symbol}",
/// decimal: ",", thousands: " " }`. Only the code is needed: what is left empty is written
/// the way the page's language writes money (`written_in`), `¥12,000` on an English page,
/// `6,50 €` on a Polish one.
pub const Entry = struct {
    code: []const u8,
    /// Empty: the currency's symbol in the page's language (`currency.symbol`: `zł` in
    /// Polish, `PLN` in English), else its code.
    symbol: []const u8 = "",
    /// `{symbol}`, `{amount}` and `{code}` are replaced; `{amount}` must be there. Empty:
    /// where the language puts the symbol.
    format: []const u8 = "",
    /// Empty: the language's separators, the thousands one too.
    decimal: []const u8 = "",
    /// Read only when `decimal` is set.
    thousands: []const u8 = ",",
};

pub const symbol_len_max: u32 = 8;
pub const format_len_max: u32 = 32;
/// The separators an amount may be written with; anything else would read as another number.
pub const decimal_separators = [_][]const u8{ ".", "," };
pub const thousands_separators = [_][]const u8{ ",", ".", " ", no_break, "'", "" };
/// A space a line never breaks at: between an amount and its symbol, and between thousands
/// where a language groups them with a space.
pub const no_break = "\u{a0}";

/// How a language writes money: its separators, and whether the symbol comes first.
pub const Way = struct {
    /// A language code's first part (`pl` for `pl-PL`), or the whole code for a region
    /// that writes otherwise (`pt-br`).
    language: []const u8,
    decimal: []const u8,
    thousands: []const u8,
    /// `$6.50`; else `6,50 $`, the symbol after a space.
    before: bool,
    /// A space between a symbol that comes first and the amount (`€ 6,50` in Dutch). A
    /// symbol that is a word (`CHF`) always has one.
    spaced: bool = false,
};

/// English's way, and every language this list does not name.
pub const english: Way = .{
    .language = "en",
    .decimal = ".",
    .thousands = ",",
    .before = true,
};

/// The languages that write money otherwise than English, by the common usage of each.
pub const ways = [_]Way{
    way_after("bg", ",", no_break),
    way_after("cs", ",", no_break),
    way_after("da", ",", "."),
    way_after("de", ",", "."),
    way_after("el", ",", "."),
    way_after("es", ",", "."),
    way_after("et", ",", no_break),
    way_after("fi", ",", no_break),
    way_after("fr", ",", no_break),
    way_after("hr", ",", "."),
    way_after("hu", ",", no_break),
    .{
        .language = "id",
        .decimal = ",",
        .thousands = ".",
        .before = true,
    },
    way_after("it", ",", "."),
    way_after("lt", ",", no_break),
    way_after("lv", ",", no_break),
    way_after("nb", ",", no_break),
    .{
        .language = "nl",
        .decimal = ",",
        .thousands = ".",
        .before = true,
        .spaced = true,
    },
    way_after("nn", ",", no_break),
    way_after("no", ",", no_break),
    way_after("pl", ",", no_break),
    way_after("pt", ",", "."),
    .{
        .language = "pt-br",
        .decimal = ",",
        .thousands = ".",
        .before = true,
        .spaced = true,
    },
    way_after("ro", ",", "."),
    way_after("ru", ",", no_break),
    way_after("sk", ",", no_break),
    way_after("sl", ",", "."),
    way_after("sr", ",", "."),
    way_after("sv", ",", no_break),
    .{
        .language = "tr",
        .decimal = ",",
        .thousands = ".",
        .before = true,
    },
    way_after("uk", ",", no_break),
    way_after("vi", ",", "."),
};

fn way_after(language: []const u8, decimal: []const u8, thousands: []const u8) Way {
    return .{
        .language = language,
        .decimal = decimal,
        .thousands = thousands,
        .before = false,
    };
}

/// How `language` (`pl`, `pt-BR`, empty for English) writes money.
pub fn way_of(language: []const u8) Way {
    std.debug.assert(ways.len > 0);

    var lower: [16]u8 = undefined;

    if (language.len == 0 or language.len > lower.len) {
        return english;
    }

    const code = std.ascii.lowerString(&lower, language);
    const first = code[0 .. std.mem.indexOfAny(u8, code, "-_") orelse code.len];

    // A region's own way first (`pt-br`), then the language's.
    for ([_][]const u8{ code, first }) |wanted| {
        for (ways) |way| {
            if (std.mem.eql(u8, way.language, wanted)) {
                return way;
            }
        }
    }

    return english;
}

/// The entry with what it leaves empty filled in the way `language` writes money: its
/// symbol in that language (`currency.symbol`), where the symbol goes and the separators.
/// What the entry says stays.
pub fn written_in(entry: Entry, language: []const u8) Entry {
    std.debug.assert(entry.code.len > 0);

    const way = way_of(language);
    var out = entry;

    if (out.symbol.len == 0) {
        out.symbol = currency.symbol(entry.code, language);
    }

    if (out.decimal.len == 0) {
        out.decimal = way.decimal;
        out.thousands = way.thousands;
    }

    if (out.format.len == 0) {
        const spaced = way.spaced or !is_sign(out.symbol);

        out.format = if (!way.before)
            "{amount}" ++ no_break ++ "{symbol}"
        else if (spaced)
            "{symbol}" ++ no_break ++ "{amount}"
        else
            "{symbol}{amount}";
    }

    std.debug.assert(out.format.len > 0 and out.decimal.len > 0);

    return out;
}

/// The symbol an entry writes on a page in `language`: its own, else the currency's symbol
/// in that language (`zł` in Polish, `PLN` in English), else its code.
pub fn symbol_of(entry: Entry, language: []const u8) []const u8 {
    std.debug.assert(entry.code.len > 0);

    return if (entry.symbol.len > 0) entry.symbol else currency.symbol(entry.code, language);
}

/// Whether a symbol ends in a currency sign (`$`, `CN¥`, `₹`), which is written against
/// the amount; a word (`CHF`, `zł`) is set apart by a space.
fn is_sign(symbol: []const u8) bool {
    std.debug.assert(symbol.len > 0);

    var last: u21 = 0;
    // Dropped error: a symbol that is not UTF-8 is no sign; it is set apart like a word.
    var view = std.unicode.Utf8View.init(symbol) catch return false;
    var points = view.iterator();

    while (points.nextCodepoint()) |point| {
        last = point;
    }

    return last == '$' or
        (last >= 0xA2 and last <= 0xA5) or
        (last >= 0x20A0 and last <= 0x20CF) or
        last == 0x058F or
        last == 0x09F3 or
        last == 0x0E3F or
        last == 0x17DB;
}

/// Why an entry cannot be a site currency, or null.
pub fn entry_problem(entry: Entry) ?[]const u8 {
    std.debug.assert(format_len_max > 0);

    if (currency.find(entry.code) == null) {
        return "a currency is an ISO 4217 code";
    }

    if (entry.symbol.len > symbol_len_max or entry.format.len > format_len_max) {
        return "a symbol is up to 8 bytes, a format up to 32";
    }

    if (entry.format.len > 0 and std.mem.indexOf(u8, entry.format, "{amount}") == null) {
        return "a format holds {amount}";
    }

    // No decimal separator: the language's pair, the thousands one unread.
    if (entry.decimal.len == 0) {
        return null;
    }

    if (!listed(&decimal_separators, entry.decimal)) {
        return "a decimal separator is . or ,";
    }

    if (!listed(&thousands_separators, entry.thousands)) {
        return "a thousands separator is , or . or ' or a space, or none";
    }

    if (std.mem.eql(u8, entry.decimal, entry.thousands)) {
        return "the decimal and thousands separators differ";
    }

    return null;
}

fn listed(choices: []const []const u8, separator: []const u8) bool {
    std.debug.assert(choices.len > 0);

    for (choices) |choice| {
        if (std.mem.eql(u8, choice, separator)) {
            return true;
        }
    }

    return false;
}

/// An amount in minor units as the entry writes it: 123456 GBP is `£1,234.56`. What the
/// entry leaves empty is written the English way; `written_in` fills it for a language.
pub fn format(buffer: []u8, amount: i64, given: Entry) []const u8 {
    std.debug.assert(buffer.len >= 64);
    std.debug.assert(given.code.len > 0);

    const entry = written_in(given, "");
    const digits: u8 = if (currency.find(entry.code)) |found| found.digits else 2;
    var number_buffer: [48]u8 = undefined;
    const magnitude: i64 = @intCast(@abs(amount));
    const number = grouped(&number_buffer, magnitude, digits, entry);
    const symbol = entry.symbol;
    var writer = std.Io.Writer.fixed(buffer);
    var rest = entry.format;

    if (amount < 0) {
        writer.writeByte('-') catch return buffer[0..0];
    }

    while (rest.len > 0) {
        const placeholders = [_][2][]const u8{
            .{ "{symbol}", symbol },
            .{ "{amount}", number },
            .{ "{code}", entry.code },
        };
        var replaced = false;

        for (placeholders) |placeholder| {
            if (std.mem.startsWith(u8, rest, placeholder[0])) {
                writer.writeAll(placeholder[1]) catch return buffer[0..writer.end];
                rest = rest[placeholder[0].len..];
                replaced = true;
                break;
            }
        }

        if (!replaced) {
            writer.writeByte(rest[0]) catch return buffer[0..writer.end];
            rest = rest[1..];
        }
    }

    return buffer[0..writer.end];
}

/// A positive amount's digits with the entry's separators: `1,234.56`, `1 234,56`.
fn grouped(buffer: *[48]u8, amount: i64, digits: u8, entry: Entry) []const u8 {
    std.debug.assert(digits <= 4);

    std.debug.assert(amount >= 0);

    var plain_buffer: [32]u8 = undefined;
    const unsigned = format_minor(&plain_buffer, amount, digits);
    const dot = std.mem.indexOfScalar(u8, unsigned, '.') orelse unsigned.len;
    var writer = std.Io.Writer.fixed(buffer);

    for (unsigned[0..dot], 0..) |char, index| {
        const left = dot - index;

        if (index > 0 and left % 3 == 0) {
            writer.writeAll(entry.thousands) catch return buffer[0..writer.end];
        }

        writer.writeByte(char) catch return buffer[0..writer.end];
    }

    if (dot < unsigned.len) {
        writer.writeAll(entry.decimal) catch return buffer[0..writer.end];
        writer.writeAll(unsigned[dot + 1 ..]) catch return buffer[0..writer.end];
    }

    return buffer[0..writer.end];
}

/// An amount in minor units as people write it: 850 with 2 digits is `8.50`, 850 with 0 is
/// `850`, -5 with 2 is `-0.05`.
pub fn format_minor(buffer: []u8, amount: i64, digits: u8) []const u8 {
    std.debug.assert(buffer.len >= 32);
    std.debug.assert(digits <= 4);

    const scale = std.math.powi(u64, 10, digits) catch unreachable;
    const magnitude = @abs(amount);
    const sign: []const u8 = if (amount < 0) "-" else "";
    const whole = magnitude / scale;
    const fraction = magnitude % scale;
    const written = if (digits == 0)
        std.fmt.bufPrint(buffer, "{s}{d}", .{ sign, whole })
    else
        std.fmt.bufPrint(buffer, "{s}{d}.{d:0>[3]}", .{ sign, whole, fraction, digits });

    return written catch buffer[0..0];
}

/// An amount people wrote (`8.5`, `8.50`, `850`) in minor units, or null when it is not a
/// number or has more decimals than the currency.
pub fn parse_decimal(text: []const u8, digits: u8) ?i64 {
    std.debug.assert(digits <= 4);

    const trimmed = std.mem.trim(u8, text, " ");

    if (trimmed.len == 0 or trimmed.len > 24) {
        return null;
    }

    const negative = trimmed[0] == '-';
    const unsigned = if (negative) trimmed[1..] else trimmed;
    const dot = std.mem.indexOfScalar(u8, unsigned, '.');
    const whole_text = if (dot) |at| unsigned[0..at] else unsigned;
    const fraction_text = if (dot) |at| unsigned[at + 1 ..] else "";

    if (fraction_text.len > digits or (whole_text.len == 0 and fraction_text.len == 0)) {
        return null;
    }

    const whole = number_of(whole_text) orelse return null;
    var fraction = number_of(fraction_text) orelse return null;

    for (fraction_text.len..digits) |_| {
        fraction *= 10;
    }

    const scale = std.math.powi(i64, 10, digits) catch unreachable;
    const scaled = std.math.mul(i64, whole, scale) catch return null;
    const amount = std.math.add(i64, scaled, fraction) catch return null;

    return if (negative) -amount else amount;
}

/// Digits as a number; empty is 0.
fn number_of(text: []const u8) ?i64 {
    std.debug.assert(text.len <= 24);

    if (text.len == 0) {
        return 0;
    }

    return std.fmt.parseInt(i64, text, 10) catch null;
}

test "amounts: written and read back by the currency's digits" {
    var buffer: [32]u8 = undefined;

    try std.testing.expectEqualStrings("8.50", format_minor(&buffer, 850, 2));
    try std.testing.expectEqualStrings("850", format_minor(&buffer, 850, 0));
    try std.testing.expectEqualStrings("-0.05", format_minor(&buffer, -5, 2));
    try std.testing.expectEqualStrings("1.234", format_minor(&buffer, 1234, 3));
    try std.testing.expectEqual(@as(?i64, 850), parse_decimal("8.5", 2));
    try std.testing.expectEqual(@as(?i64, 850), parse_decimal("8.50", 2));
    try std.testing.expectEqual(@as(?i64, 800), parse_decimal("8", 2));
    try std.testing.expectEqual(@as(?i64, -5), parse_decimal("-0.05", 2));
    try std.testing.expect(parse_decimal("8.505", 2) == null);
    try std.testing.expect(parse_decimal("eight", 2) == null);
    try std.testing.expect(parse_decimal("", 2) == null);
}

test "entries: the site's symbol, format and separators" {
    var buffer: [64]u8 = undefined;
    const pound: Entry = .{
        .code = "GBP",
        .symbol = "£",
    };
    const euro: Entry = .{
        .code = "EUR",
        .symbol = "€",
        .format = "{amount} {symbol}",
        .decimal = ",",
        .thousands = " ",
    };

    try std.testing.expectEqualStrings("£9.25", format(&buffer, 925, pound));
    try std.testing.expectEqualStrings("£1,234.56", format(&buffer, 123456, pound));
    try std.testing.expectEqualStrings("1 234,56 €", format(&buffer, 123456, euro));
    try std.testing.expectEqualStrings("¥1,500", format(&buffer, 1500, .{
        .code = "JPY",
    }));
    try std.testing.expectEqualStrings(
        "9.25 GBP",
        format(&buffer, 925, .{
            .code = "GBP",
            .format = "{amount} {code}",
        }),
    );
    try std.testing.expectEqualStrings("-£0.05", format(&buffer, -5, pound));
    try std.testing.expect(entry_problem(pound) == null);
    try std.testing.expect(entry_problem(.{
        .code = "GBP",
        .format = "{symbol}",
    }) != null);
    try std.testing.expect(entry_problem(.{
        .code = "ZZZ",
    }) != null);
    try std.testing.expect(entry_problem(.{
        .code = "GBP",
        .decimal = ";",
    }) != null);
    const same: Entry = .{
        .code = "GBP",
        .thousands = ".",
        .decimal = ".",
    };
    try std.testing.expect(entry_problem(same) != null);
    try std.testing.expect(entry_problem(euro) == null);
}

test "money: every currency written the way the page's language writes it" {
    var buffer: [64]u8 = undefined;
    const yen: Entry = .{
        .code = "JPY",
    };
    const euro: Entry = .{
        .code = "EUR",
    };

    try std.testing.expectEqualStrings("¥12,000", format(&buffer, 12000, written_in(yen, "en")));
    try std.testing.expectEqualStrings("€6.50", format(&buffer, 650, written_in(euro, "")));
    try std.testing.expectEqualStrings("$6.50", format(&buffer, 650, .{
        .code = "USD",
    }));
    try std.testing.expectEqualStrings(
        "6,50" ++ no_break ++ "€",
        format(&buffer, 650, written_in(euro, "pl")),
    );
    try std.testing.expectEqualStrings(
        "1" ++ no_break ++ "234,56" ++ no_break ++ "zł",
        format(&buffer, 123456, written_in(.{
            .code = "PLN",
        }, "pl-PL")),
    );
    try std.testing.expectEqualStrings(
        "12.000" ++ no_break ++ "¥",
        format(&buffer, 12000, written_in(yen, "de")),
    );
    try std.testing.expectEqualStrings(
        "R$" ++ no_break ++ "6,50",
        format(&buffer, 650, written_in(.{
            .code = "BRL",
        }, "pt-BR")),
    );
    // A symbol that is a word is set apart; a local sign (`zł`) is written only in its own
    // language, the code elsewhere, as CLDR has it.
    try std.testing.expectEqualStrings("CHF" ++ no_break ++ "6.50", format(&buffer, 650, .{
        .code = "CHF",
    }));
    try std.testing.expectEqualStrings("PLN" ++ no_break ++ "29.00", format(&buffer, 2900, .{
        .code = "PLN",
    }));
    try std.testing.expectEqualStrings(
        "99,00" ++ no_break ++ "PLN",
        format(&buffer, 9900, written_in(.{
            .code = "PLN",
        }, "de")),
    );
    try std.testing.expectEqualStrings("US$99.00", format(&buffer, 9900, written_in(.{
        .code = "USD",
    }, "en-GB")));
    try std.testing.expectEqualStrings(
        "USD" ++ no_break ++ "99.00",
        format(&buffer, 9900, written_in(.{
            .code = "USD",
        }, "en-AU")),
    );
    try std.testing.expectEqualStrings("$99.00", format(&buffer, 9900, written_in(.{
        .code = "AUD",
    }, "en-AU")));
    try std.testing.expectEqualStrings("CA$99.00", format(&buffer, 9900, written_in(.{
        .code = "CAD",
    }, "en")));
    try std.testing.expectEqualStrings(
        "99,00" ++ no_break ++ "USD",
        format(&buffer, 9900, written_in(.{
            .code = "USD",
        }, "pl")),
    );
    try std.testing.expect(entry_problem(euro) == null);
}

test "money: a negative amount keeps its sign in front" {
    var buffer: [64]u8 = undefined;

    try std.testing.expectEqualStrings("-¥12,000", format(&buffer, -12000, .{
        .code = "JPY",
    }));
    try std.testing.expectEqualStrings(
        "-6,50" ++ no_break ++ "€",
        format(&buffer, -650, written_in(.{
            .code = "EUR",
        }, "pl")),
    );
}

test "money: what a plugin declares wins over the language's way" {
    var buffer: [64]u8 = undefined;
    const declared: Entry = .{
        .code = "EUR",
        .symbol = "EUR",
        .format = "{symbol} {amount}",
        .decimal = ".",
        .thousands = "'",
    };
    const symbol_only: Entry = .{
        .code = "PLN",
        .symbol = "PLN",
    };

    try std.testing.expectEqualStrings(
        "EUR 1'234.56",
        format(&buffer, 123456, written_in(declared, "pl")),
    );
    try std.testing.expectEqualStrings(
        "1" ++ no_break ++ "234,56" ++ no_break ++ "PLN",
        format(&buffer, 123456, written_in(symbol_only, "pl")),
    );
    try std.testing.expectEqualStrings("PLN", symbol_of(symbol_only, "pl"));
    try std.testing.expectEqualStrings("zł", symbol_of(.{
        .code = "PLN",
    }, "pl"));
    try std.testing.expectEqualStrings("PLN", symbol_of(.{
        .code = "PLN",
    }, "en"));
}
