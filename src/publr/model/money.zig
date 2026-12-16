//! Amounts in minor units and the site's currencies: how one is written for people and
//! read back from what they type. An amount is written as CLDR (and so ICU and browsers'
//! `Intl.NumberFormat` with `style: "currency"`) writes it in the page's language:
//! `PLN 1,234.56` in English, `1234,56 zł` and `12 345,67 zł` in Polish, `1.234,56 €` in
//! German, `-$6.50`, `€ -6,50` in Dutch.

const std = @import("std");
const currency = @import("currency.zig");
const cldr = currency.cldr;

/// A currency as the site shows it: `{ code: "GBP", symbol: "£", format: "{symbol}{amount}" }`,
/// or for euros in France `{ code: "EUR", symbol: "€", format: "{amount} {symbol}",
/// decimal: ",", thousands: " " }`. Only the code is needed: what is left empty is written
/// the way the page's language writes money (`format`), `¥12,000` on an English page,
/// `6,50 €` on a Polish one. How digits are grouped (`1234,56` but `12 345,67` in Polish,
/// `1,23,456.00` in Indian English) and the minus sign are always the language's.
pub const Entry = struct {
    code: []const u8,
    /// Empty: the currency's symbol in the page's language (`currency.symbol`: `zł` in
    /// Polish, `PLN` in English), else its code.
    symbol: []const u8 = "",
    /// `{symbol}`, `{amount}` and `{code}` are replaced; `{amount}` must be there; a
    /// negative amount's minus sign comes first. Empty: the language's pattern, where it puts
    /// the symbol and the minus sign, with a no-break space between a symbol that ends in a
    /// letter and the digits (`PLN 6.50`, `$6.50`).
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

/// How a language writes money: its separators, grouping, minus sign and where the symbol
/// goes, from CLDR (`cldr_money.zig`).
pub const Way = cldr.Way;

/// How `language` (`pl`, `pt-BR`, `en_IN`, empty for English) writes money: its region's
/// way where CLDR's table names the region (`pt-br`, `en-in`), else its language's, else
/// English's.
pub fn way_of(language: []const u8) *const Way {
    std.debug.assert(cldr.ways.len > 0);

    var lower: [16]u8 = undefined;
    const english = &cldr.ways[0];

    std.debug.assert(std.mem.eql(u8, english.code, "en"));

    if (language.len == 0 or language.len > lower.len) {
        return english;
    }

    const code = std.ascii.lowerString(&lower, language);

    // `pt_BR` is named `pt-br` in the table.
    std.mem.replaceScalar(u8, code, '_', '-');

    const first = code[0 .. std.mem.indexOfScalar(u8, code, '-') orelse code.len];

    for ([_][]const u8{ code, first }) |wanted| {
        for (&cldr.ways) |*way| {
            if (std.mem.eql(u8, way.code, wanted)) {
                return way;
            }
        }
    }

    return english;
}

/// The symbol an entry writes on a page in `language`: its own, else the currency's symbol
/// in that language (`zł` in Polish, `PLN` in English), else its code.
pub fn symbol_of(entry: Entry, language: []const u8) []const u8 {
    std.debug.assert(entry.code.len > 0);

    return if (entry.symbol.len > 0) entry.symbol else currency.symbol(entry.code, language);
}

/// Whether a code point is a sign or a space (Unicode's S and Z categories, the signs a
/// currency symbol may end in): CLDR's currency spacing puts no space between such an end
/// and the digits (`$6.50`, `CN¥6.50`), and a no-break space after any other (`PLN 6.50`,
/// `Kč 6.50`, `Cg. 6.50`).
fn sign_or_space(point: u21) bool {
    std.debug.assert(point <= 0x10FFFF);

    const ascii_signs = "$+<=>^`|~ ";
    const latin_signs = [_]u21{ 0xA0, 0xA6, 0xA8, 0xA9, 0xAC, 0xAE, 0xAF, 0xB0, 0xB1, 0xB4 } ++
        [_]u21{ 0xB8, 0xD7, 0xF7, 0x58F, 0x60B, 0x9F2, 0x9F3, 0x9FB, 0xAF1, 0xBF9, 0xE3F } ++
        [_]u21{ 0x17DB, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xA838, 0xFDFC } ++
        [_]u21{ 0xFE69, 0xFF04, 0xFFE0, 0xFFE1, 0xFFE5, 0xFFE6 };

    if (point < 0x80) {
        return std.mem.indexOfScalar(u8, ascii_signs, @intCast(point)) != null;
    }

    return std.mem.indexOfScalar(u21, &latin_signs, point) != null or
        (point >= 0xA2 and point <= 0xA5) or
        (point >= 0x7FE and point <= 0x7FF) or
        (point >= 0x2000 and point <= 0x200A) or
        (point >= 0x20A0 and point <= 0x20C0);
}

/// A symbol's first or last code point; 0 (a letter's place) for one that is not UTF-8.
fn end_of(symbol: []const u8, last: bool) u21 {
    std.debug.assert(symbol.len > 0);

    var found: u21 = 0;
    // Dropped error: a symbol that is not UTF-8 is set apart like a word.
    var view = std.unicode.Utf8View.init(symbol) catch return 0;
    var points = view.iterator();

    while (points.nextCodepoint()) |point| {
        found = point;

        if (!last) {
            break;
        }
    }

    return found;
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

/// An amount in minor units as the entry writes it on a page in `language` (`pl`, `en-GB`,
/// empty for English): 123456 GBP is `£1,234.56` in English. What the entry leaves empty is
/// written the way the language writes money, as CLDR has it.
pub fn format(buffer: []u8, amount: i64, entry: Entry, language: []const u8) []const u8 {
    std.debug.assert(buffer.len >= 64);
    std.debug.assert(entry.code.len > 0);

    var writer = std.Io.Writer.fixed(buffer);

    // Dropped error: a buffer too small keeps what fits. 64 bytes hold any amount with a
    // symbol of `symbol_len_max` in a language's pattern; a longer declared format is cut.
    write_amount(&writer, amount, entry, language) catch return buffer[0..writer.end];

    return buffer[0..writer.end];
}

fn write_amount(
    writer: *std.Io.Writer,
    amount: i64,
    entry: Entry,
    language: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(entry.code.len > 0);

    const way = way_of(language);
    const symbol = symbol_of(entry, language);
    const declared = entry.format.len > 0;
    const negative = amount < 0;
    // The language's own pattern for a negative amount places the sign itself (`€ -6,50`).
    const placed = !declared and negative and way.negative.len > 0;
    const pattern = if (declared) entry.format else if (placed) way.negative else way.positive;
    // CLDR's currency spacing, for the language's patterns only: a no-break space between
    // the digits and a symbol whose end next to them is not a sign (`PLN 6.50`, `$6.50`).
    const space_after_symbol = !declared and !sign_or_space(end_of(symbol, true));
    const space_before_symbol = !declared and !sign_or_space(end_of(symbol, false));
    var rest = pattern;

    if (negative and !placed) {
        try writer.writeAll(way.minus);
    }

    while (rest.len > 0) {
        if (taken(&rest, "{symbol}")) {
            try writer.writeAll(symbol);

            if (space_after_symbol and std.mem.startsWith(u8, rest, "{amount}")) {
                try writer.writeAll(no_break);
            }
        } else if (taken(&rest, "{amount}")) {
            try grouped(writer, amount, entry, way);

            if (space_before_symbol and std.mem.startsWith(u8, rest, "{symbol}")) {
                try writer.writeAll(no_break);
            }
        } else if (taken(&rest, "{code}")) {
            try writer.writeAll(entry.code);
        } else if (placed and taken(&rest, "{minus}")) {
            try writer.writeAll(way.minus);
        } else {
            try writer.writeByte(rest[0]);
            rest = rest[1..];
        }
    }
}

/// Whether `rest` starts with `placeholder`, which is then taken off it.
fn taken(rest: *[]const u8, placeholder: []const u8) bool {
    std.debug.assert(placeholder.len > 0);

    if (!std.mem.startsWith(u8, rest.*, placeholder)) {
        return false;
    }

    rest.* = rest.*[placeholder.len..];

    return true;
}

/// An amount's digits without its sign, with the entry's separators, else the language's,
/// grouped the language's way: `1,234.56`, `1234,56` and `12 345,67` in Polish,
/// `1,23,456.00` in Indian English.
fn grouped(
    writer: *std.Io.Writer,
    amount: i64,
    entry: Entry,
    way: *const Way,
) std.Io.Writer.Error!void {
    std.debug.assert(way.group_first > 0 and way.group_rest > 0);

    const digits: u8 = if (currency.find(entry.code)) |found| found.digits else 2;
    const decimal = if (entry.decimal.len > 0) entry.decimal else way.decimal;
    const group = if (entry.decimal.len > 0) entry.thousands else way.group;
    var plain_buffer: [32]u8 = undefined;
    const plain = format_minor(&plain_buffer, amount, digits);
    const unsigned = if (amount < 0) plain[1..] else plain;
    const dot = std.mem.indexOfScalar(u8, unsigned, '.') orelse unsigned.len;
    // CLDR's minimum grouping digits: with 2, `1234` stays whole.
    const grouping = dot >= @as(usize, way.group_first) + way.group_min;

    std.debug.assert(unsigned.len > 0);

    for (unsigned[0..dot], 0..) |char, index| {
        const left = dot - index;
        const boundary = left == way.group_first or
            (left > way.group_first and (left - way.group_first) % way.group_rest == 0);

        if (grouping and index > 0 and boundary) {
            try writer.writeAll(group);
        }

        try writer.writeByte(char);
    }

    if (dot < unsigned.len) {
        try writer.writeAll(decimal);
        try writer.writeAll(unsigned[dot + 1 ..]);
    }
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

    try std.testing.expectEqualStrings("£9.25", format(&buffer, 925, pound, ""));
    try std.testing.expectEqualStrings("£1,234.56", format(&buffer, 123456, pound, ""));
    try std.testing.expectEqualStrings("1 234,56 €", format(&buffer, 123456, euro, ""));
    try std.testing.expectEqualStrings("¥1,500", format(&buffer, 1500, .{
        .code = "JPY",
    }, ""));
    try std.testing.expectEqualStrings(
        "9.25 GBP",
        format(&buffer, 925, .{
            .code = "GBP",
            .format = "{amount} {code}",
        }, ""),
    );
    try std.testing.expectEqualStrings("-£0.05", format(&buffer, -5, pound, ""));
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

/// `text` with `_` as a no-break space and `^` as a narrow one, as CLDR writes them.
fn spaced(comptime text: []const u8) []const u8 {
    comptime std.debug.assert(text.len > 0);

    comptime var out: []const u8 = "";

    inline for (text) |char| {
        out = out ++ switch (char) {
            '_' => no_break,
            '^' => "\u{202f}",
            else => &[_]u8{char},
        };
    }

    return out;
}

test "money: written as CLDR (ICU, Intl.NumberFormat) writes it in each language" {
    var buffer: [64]u8 = undefined;
    // Language, currency, amount in minor units, the text.
    const Case = struct {
        []const u8,
        []const u8,
        i64,
        []const u8,
    };
    // Each as `new Intl.NumberFormat(language, { style: "currency", currency: code })`
    // writes it: the patterns, separators, grouping and minus signs of CLDR 49.
    const cases = [_]Case{
        .{ "en", "PLN", 123456, spaced("PLN_1,234.56") },
        .{ "", "USD", -650, "-$6.50" },
        .{ "en", "PLN", -650, spaced("-PLN_6.50") },
        .{ "en", "JPY", 12000, "¥12,000" },
        .{ "en", "CAD", 9900, "CA$99.00" },
        .{ "en", "CHF", 650, spaced("CHF_6.50") },
        .{ "en-GB", "USD", 9900, "US$99.00" },
        .{ "en-AU", "USD", 9900, spaced("USD_99.00") },
        .{ "en-AU", "AUD", 9900, "$99.00" },
        .{ "en-IN", "INR", 1234567890, "₹1,23,45,678.90" },
        .{ "pl", "PLN", 123456, spaced("1234,56_zł") },
        .{ "pl-PL", "PLN", 1234567, spaced("12_345,67_zł") },
        .{ "pl", "EUR", -650, spaced("-6,50_€") },
        .{ "pl", "USD", 9900, spaced("99,00_USD") },
        .{ "pl", "JPY", 12000, spaced("12_000_JPY") },
        .{ "pl", "JPY", 1500, spaced("1500_JPY") },
        .{ "de", "EUR", 123456, spaced("1.234,56_€") },
        .{ "de", "JPY", 12000, spaced("12.000_¥") },
        .{ "de", "PLN", 9900, spaced("99,00_PLN") },
        .{ "pt", "EUR", 123456, spaced("1234,56_€") },
        .{ "pt-PT", "EUR", 1234567, spaced("12_345,67_€") },
        .{ "pt-BR", "BRL", -650, spaced("-R$_6,50") },
        .{ "pt_BR", "BRL", 123456, spaced("R$_1.234,56") },
        .{ "fr", "EUR", 123456, spaced("1^234,56_€") },
        .{ "fr-CA", "CAD", 123456, spaced("1_234,56_$") },
        .{ "es", "EUR", 123450, spaced("1234,50_€") },
        .{ "es-MX", "MXN", 123450, "$1,234.50" },
        .{ "nl", "EUR", -650, spaced("€_-6,50") },
        .{ "nl", "EUR", 123456, spaced("€_1.234,56") },
        .{ "fi", "EUR", -650, spaced("−6,50_€") },
        .{ "tr", "TRY", 123450, "₺1.234,50" },
        .{ "cs", "CZK", 123450, spaced("1_234,50_Kč") },
        // A language the table does not name writes English's way.
        .{ "ja", "USD", 123456, "$1,234.56" },
    };

    for (cases) |case| {
        const entry: Entry = .{
            .code = case[1],
        };

        try std.testing.expectEqualStrings(
            case[3],
            format(&buffer, case[2], entry, case[0]),
        );
    }
}

test "money: every language CLDR's table names writes a whole amount" {
    var buffer: [64]u8 = undefined;

    for (cldr.ways) |way| {
        try std.testing.expectEqualStrings(way.code, way_of(way.code).code);
        try std.testing.expect(std.mem.indexOf(u8, way.positive, "{amount}") != null);
        try std.testing.expect(std.mem.indexOf(u8, way.positive, "{symbol}") != null);
        try std.testing.expect(way.negative.len == 0 or
            std.mem.indexOf(u8, way.negative, "{minus}") != null);

        // The largest amount there is fits, its symbol and every digit written.
        const text = format(&buffer, std.math.minInt(i64), .{
            .code = "EUR",
        }, way.code);
        const symbol = currency.symbol("EUR", way.code);
        const digits_at = std.mem.indexOfAny(u8, text, "0123456789").?;

        try std.testing.expect(std.mem.indexOf(u8, text, symbol) != null);
        try std.testing.expect(std.mem.startsWith(u8, text[digits_at..], "92"));
        try std.testing.expect(std.mem.indexOf(u8, text, "08") != null);
    }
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
        "EUR 123'456.78",
        format(&buffer, 12345678, declared, "pl"),
    );
    // Grouping and the minus sign stay the language's: Polish leaves 4 digits whole.
    try std.testing.expectEqualStrings("EUR 1234.56", format(&buffer, 123456, declared, "pl"));
    try std.testing.expectEqualStrings(
        "−EUR 1'234.56",
        format(&buffer, -123456, declared, "fi"),
    );
    try std.testing.expectEqualStrings(
        spaced("12_345,67_PLN"),
        format(&buffer, 1234567, symbol_only, "pl"),
    );
    try std.testing.expectEqualStrings("PLN", symbol_of(symbol_only, "pl"));
    try std.testing.expectEqualStrings("zł", symbol_of(.{
        .code = "PLN",
    }, "pl"));
    try std.testing.expectEqualStrings("PLN", symbol_of(.{
        .code = "PLN",
    }, "en"));
}
