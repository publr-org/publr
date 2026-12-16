//! Writes `src/publr/model/cldr_money.zig`: how each language writes an amount of money, from
//! the Unicode CLDR, the data browsers' `Intl.NumberFormat` and ICU write money with
//! (`style: "currency"`, `currencyDisplay: "symbol"`).
//!
//! The data is cldr-json 49.0.0 (CLDR 49), two files a locale, both resolved (each locale's
//! holds what it inherits):
//!
//! - `cldr-numbers-full/main/<locale>/currencies.json`: each currency's `symbol` (not the
//!   narrow one: `zł` is the narrow symbol everywhere, the symbol only in Polish);
//! - `cldr-numbers-full/main/<locale>/numbers.json`: the `latn` digits' decimal, group and
//!   minus signs, `minimumGroupingDigits`, and the standard currency pattern
//!   (`¤#,##0.00`, `#,##0.00 ¤`, `¤ #,##0.00;¤ -#,##0.00`). Its `currencySpacing` must be
//!   CLDR's usual one, which `money.zig` applies: a no-break space between a symbol and the
//!   digits when the symbol's end next to them is not a sign or a space (`PLN 6.50`, `$6.50`).
//!
//! Fetch the locales named in `languages` below into one folder, then run, from publr:
//!
//!   u=https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json
//!   for l in en en-GB en-AU en-CA en-NZ en-IN en-IE fr-CA es-MX pt pt-PT bg cs da de el es \
//!     et fi fr hr hu id it lt lv nb nl nn no pl ro ru sk sl sr sv tr uk vi; do
//!     mkdir -p <cldr>/$l
//!     for f in currencies numbers; do
//!       curl -sfo <cldr>/$l/$f.json $u/cldr-numbers-full/main/$l/$f.json
//!     done
//!   done
//!   zig run --dep currency -Mroot=scripts/cldr_money.zig \
//!     -Mcurrency=src/publr/model/currency.zig -- <cldr> src/publr/model/cldr_money.zig
//!   zig fmt src/publr/model/cldr_money.zig
//!
//! Only the currencies core lists (`currency.all`) and these languages are kept, and of the
//! symbols only one that differs from the currency's code. A region (`en-GB`) keeps only the
//! symbols that differ from its language's; its way of writing amounts is kept whole.
const std = @import("std");
const currency = @import("currency");

const cldr_version = "49.0.0";
const file_bytes_max: u32 = 1 << 20;
/// The longest symbol a site's entry may hold (`money.symbol_len_max`).
const symbol_len_max: u32 = 8;
/// Pairs are packed into lines of up to this many bytes.
const line_len_max: u32 = 88;
/// The only `currencySpacing` `money.zig` applies, before and after the symbol alike.
const spacing_currency_match = "[[:^S:]&[:^Z:]]";
const spacing_surrounding_match = "[:digit:]";
const spacing_insert_between = "\u{a0}";

const Language = struct {
    /// How Publr names it, lowercase: `pl`, `en-gb`.
    key: []const u8,
    /// CLDR's locale folder: `pt-PT` for `pt`, since CLDR's `pt` is Brazil's.
    locale: []const u8,
    /// A region's language, whose symbols it differs from; null for a language.
    base: ?[]const u8 = null,
};

const languages = [_]Language{
    language("en", "en"),
    language("bg", "bg"),
    language("cs", "cs"),
    language("da", "da"),
    language("de", "de"),
    language("el", "el"),
    language("es", "es"),
    language("et", "et"),
    language("fi", "fi"),
    language("fr", "fr"),
    language("hr", "hr"),
    language("hu", "hu"),
    language("id", "id"),
    language("it", "it"),
    language("lt", "lt"),
    language("lv", "lv"),
    language("nb", "nb"),
    language("nl", "nl"),
    language("nn", "nn"),
    language("no", "no"),
    language("pl", "pl"),
    language("pt", "pt-PT"),
    language("ro", "ro"),
    language("ru", "ru"),
    language("sk", "sk"),
    language("sl", "sl"),
    language("sr", "sr"),
    language("sv", "sv"),
    language("tr", "tr"),
    language("uk", "uk"),
    language("vi", "vi"),
    region("en-au", "en-AU", "en"),
    region("en-ca", "en-CA", "en"),
    region("en-gb", "en-GB", "en"),
    region("en-ie", "en-IE", "en"),
    region("en-in", "en-IN", "en"),
    region("en-nz", "en-NZ", "en"),
    region("es-mx", "es-MX", "es"),
    region("fr-ca", "fr-CA", "fr"),
    region("pt-br", "pt", "pt"),
};

fn language(key: []const u8, locale: []const u8) Language {
    std.debug.assert(key.len > 0);
    std.debug.assert(locale.len >= key.len);

    return .{
        .key = key,
        .locale = locale,
    };
}

fn region(key: []const u8, locale: []const u8, base: []const u8) Language {
    std.debug.assert(std.mem.startsWith(u8, key, base));
    std.debug.assert(locale.len > 0);

    return .{
        .key = key,
        .locale = locale,
        .base = base,
    };
}

/// A language's way of writing an amount, as `cldr_money.zig` holds it.
const Way = struct {
    decimal: []const u8,
    group: []const u8,
    minus: []const u8,
    group_first: u8,
    group_rest: u8,
    group_min: u8,
    positive: []const u8,
    negative: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const arguments = try init.minimal.args.toSlice(arena);

    std.debug.assert(languages.len > 0);
    std.debug.assert(currency.all.len > 100);

    if (arguments.len != 3) {
        std.debug.print("usage: cldr_money <cldr folder> <out file>\n", .{});
        std.process.exit(2);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    try writer.writeAll(header);

    for (languages) |entry| {
        const own = try symbols_of(init.io, arena, arguments[1], entry.locale);
        const base: ?[]const []const u8 = if (entry.base) |key|
            try symbols_of(init.io, arena, arguments[1], locale_of(key))
        else
            null;

        try write_language(writer, entry.key, own, base);
    }

    try writer.writeAll("};\n");
    try writer.writeAll(ways_header);

    for (languages) |entry| {
        const way = try way_of(init.io, arena, arguments[1], entry.locale);

        try write_way(writer, entry.key, way);
    }

    try writer.writeAll("};\n");
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = arguments[2],
        .data = out.written(),
    });
}

const header =
    \\//! How each language writes an amount of money, from CLDR
++ " " ++ cldr_version ++ "\n" ++
    \\//! (`cldr-numbers-full`: each currency's `symbol`, and the `latn` number symbols,
    \\//! minimum grouping digits and standard currency pattern). Written by
    \\//! `scripts/cldr_money.zig`, which says how to run it again; not edited by hand.
    \\
    \\pub const cldr_version = "
++ cldr_version ++ "\";\n" ++
    \\
    \\pub const Language = struct {
    \\    /// Lowercase: `pl`, or a region that writes some symbols otherwise (`en-gb`).
    \\    code: []const u8,
    \\    /// `PLN=zł`, separated by `|` or a line break: each currency whose symbol is not its
    \\    /// code. A region lists only what differs from its language, the code included.
    \\    symbols: []const u8,
    \\};
    \\
    \\pub const languages = [_]Language{
    \\
;

const ways_header =
    \\
    \\/// How a language writes an amount: its separators, how it groups digits, its minus sign
    \\/// and where the symbol goes.
    \\pub const Way = struct {
    \\    /// Lowercase: `pl`, or a region (`en-in`, `pt-br`).
    \\    code: []const u8,
    \\    decimal: []const u8,
    \\    /// Between groups of digits: `,` in English, a no-break space in Polish.
    \\    group: []const u8,
    \\    minus: []const u8,
    \\    /// The digits in the group next to the decimal separator, and in each one before it:
    \\    /// 3 and 3 (`12,345,678`), 3 and 2 in Indian English (`1,23,45,678`).
    \\    group_first: u8,
    \\    group_rest: u8,
    \\    /// CLDR's minimum grouping digits: with 2, `1234` stays whole and `12 345` is grouped.
    \\    group_min: u8,
    \\    /// The standard currency pattern: `{symbol}{amount}`, `{amount}\u{a0}{symbol}`.
    \\    positive: []const u8,
    \\    /// A negative amount's pattern, `{minus}` where the sign goes; empty: the minus sign
    \\    /// before the positive one.
    \\    negative: []const u8,
    \\};
    \\
    \\pub const ways = [_]Way{
    \\
;

fn locale_of(key: []const u8) []const u8 {
    std.debug.assert(key.len > 0);
    std.debug.assert(languages.len > 0);

    for (languages) |entry| {
        if (std.mem.eql(u8, entry.key, key)) {
            return entry.locale;
        }
    }

    @panic("a region's language is listed");
}

/// A locale's file, parsed: its `main.<locale>.numbers` object.
fn numbers_in(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    locale: []const u8,
    file: []const u8,
) !std.json.ObjectMap {
    std.debug.assert(folder.len > 0);
    std.debug.assert(locale.len > 0);

    const path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.json", .{ folder, locale, file });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit);
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});

    return tree.object.get("main").?.object.get(locale).?.object.get("numbers").?.object;
}

/// The symbol of each of core's currencies in `locale`, in `currency.all`'s order; its code
/// where CLDR gives none.
fn symbols_of(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    locale: []const u8,
) ![]const []const u8 {
    std.debug.assert(folder.len > 0);
    std.debug.assert(locale.len > 0);

    const numbers = try numbers_in(io, arena, folder, locale, "currencies");
    const listed = numbers.get("currencies").?.object;
    const found = try arena.alloc([]const u8, currency.all.len);

    for (currency.all, found) |known, *symbol| {
        symbol.* = known.code;

        const entry = listed.get(known.code) orelse continue;
        const given = entry.object.get("symbol") orelse continue;

        symbol.* = given.string;

        if (symbol.len > symbol_len_max or std.mem.indexOfAny(u8, symbol.*, "|=\n") != null) {
            std.debug.print("{s} {s}: symbol `{s}` not kept\n", .{ locale, known.code, symbol.* });
            std.process.exit(1);
        }
    }

    return found;
}

fn write_language(
    writer: *std.Io.Writer,
    key: []const u8,
    own: []const []const u8,
    base: ?[]const []const u8,
) !void {
    std.debug.assert(own.len == currency.all.len);
    std.debug.assert(base == null or base.?.len == own.len);

    var line: u32 = 0;

    try writer.print("    .{{\n        .code = \"{s}\",\n        .symbols =\n", .{key});

    for (currency.all, own, 0..) |known, symbol, index| {
        const differs = if (base) |inherited|
            !std.mem.eql(u8, inherited[index], symbol)
        else
            !std.mem.eql(u8, known.code, symbol);

        if (!differs) {
            continue;
        }

        const pair_len: u32 = @intCast(known.code.len + 1 + symbol.len + 1);

        if (line > 0 and line + pair_len > line_len_max) {
            try writer.writeAll("\n");
            line = 0;
        }

        if (line == 0) {
            try writer.writeAll("        \\\\");
        } else {
            try writer.writeAll("|");
        }

        try writer.print("{s}={s}", .{ known.code, symbol });
        line += pair_len;
    }

    if (line == 0) {
        try writer.writeAll("        \"\"\n");
    } else {
        try writer.writeAll("\n");
    }

    try writer.writeAll("        ,\n    },\n");
}

/// How `locale` writes an amount of money, from its `numbers.json`.
fn way_of(io: std.Io, arena: std.mem.Allocator, folder: []const u8, locale: []const u8) !Way {
    std.debug.assert(folder.len > 0);
    std.debug.assert(locale.len > 0);

    const numbers = try numbers_in(io, arena, folder, locale, "numbers");
    const system = numbers.get("defaultNumberingSystem").?.string;

    if (!std.mem.eql(u8, system, "latn")) {
        fail(locale, "its digits are not latn", system);
    }

    const signs = numbers.get("symbols-numberSystem-latn").?.object;
    const formats = numbers.get("currencyFormats-numberSystem-latn").?.object;
    const grouping = numbers.get("minimumGroupingDigits").?.string;

    try spacing_checked(locale, formats.get("currencySpacing").?.object);

    const pattern = formats.get("standard").?.string;
    const split = std.mem.indexOfScalar(u8, pattern, ';');
    const positive_pattern = pattern[0 .. split orelse pattern.len];
    const negative_pattern = if (split) |at| pattern[at + 1 ..] else "";
    var way: Way = .{
        .decimal = signs.get("decimal").?.string,
        .group = signs.get("group").?.string,
        .minus = signs.get("minusSign").?.string,
        .group_first = 0,
        .group_rest = 0,
        .group_min = std.fmt.parseInt(u8, grouping, 10) catch {
            fail(locale, "minimumGroupingDigits is not a number", grouping);
        },
        .positive = "",
        .negative = "",
    };

    way.positive = try pattern_of(arena, locale, positive_pattern, &way);

    if (negative_pattern.len > 0) {
        way.negative = try pattern_of(arena, locale, negative_pattern, null);
    }

    if (way.group_min == 0 or way.group_min > 4) {
        fail(locale, "minimumGroupingDigits is out of 1 to 4", grouping);
    }

    return way;
}

fn fail(locale: []const u8, why: []const u8, value: []const u8) noreturn {
    std.debug.assert(why.len > 0);

    std.debug.print("{s}: {s}: `{s}`\n", .{ locale, why, value });
    std.process.exit(1);
}

/// Refuses a `currencySpacing` other than the one `money.zig` applies.
fn spacing_checked(locale: []const u8, spacing: std.json.ObjectMap) !void {
    std.debug.assert(locale.len > 0);

    for ([_][]const u8{ "beforeCurrency", "afterCurrency" }) |side| {
        const rule = spacing.get(side).?.object;
        const expected = [_][2][]const u8{
            .{ "currencyMatch", spacing_currency_match },
            .{ "surroundingMatch", spacing_surrounding_match },
            .{ "insertBetween", spacing_insert_between },
        };

        for (expected) |pair| {
            const given = rule.get(pair[0]).?.string;

            if (!std.mem.eql(u8, given, pair[1])) {
                fail(locale, "currencySpacing differs from the one money.zig applies", given);
            }
        }
    }
}

/// A CLDR currency pattern (`¤#,##0.00`, `¤ -#,##0.00`) as a Publr one
/// (`{symbol}{amount}`, `{symbol} {minus}{amount}`). With `way`, the number's grouping is
/// read into it; a negative pattern's number is the positive one's, as ICU reads it.
fn pattern_of(
    arena: std.mem.Allocator,
    locale: []const u8,
    pattern: []const u8,
    way: ?*Way,
) ![]const u8 {
    std.debug.assert(pattern.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    var number_at: ?usize = null;
    var number_end: usize = 0;
    var symbols: u32 = 0;
    var index: usize = 0;

    while (index < pattern.len) {
        const byte = pattern[index];

        if (std.mem.indexOfScalar(u8, "#0,.", byte) != null) {
            if (number_at != null) {
                fail(locale, "the pattern's number is in two parts", pattern);
            }

            number_at = index;
            number_end = index;

            while (number_end < pattern.len and
                std.mem.indexOfScalar(u8, "#0,.", pattern[number_end]) != null)
            {
                number_end += 1;
            }

            try out.writer.writeAll("{amount}");
            index = number_end;
            continue;
        }

        if (std.mem.startsWith(u8, pattern[index..], "¤")) {
            if (std.mem.startsWith(u8, pattern[index + "¤".len ..], "¤")) {
                fail(locale, "the pattern writes the code (¤¤)", pattern);
            }

            try out.writer.writeAll("{symbol}");
            symbols += 1;
            index += "¤".len;
            continue;
        }

        if (byte == '-') {
            try out.writer.writeAll("{minus}");
            index += 1;
            continue;
        }

        if (std.mem.indexOfScalar(u8, "'%;+E@*{}", byte) != null) {
            fail(locale, "the pattern holds a sign money.zig does not read", pattern);
        }

        try out.writer.writeByte(byte);
        index += 1;
    }

    if (number_at == null or symbols != 1) {
        fail(locale, "the pattern has not one number and one symbol", pattern);
    }

    if (way) |filled| {
        try grouping_read(locale, pattern[number_at.?..number_end], filled);
    }

    return out.written();
}

/// The group sizes of a pattern's number (`#,##0.00` 3 and 3, `#,##,##0.00` 3 and 2).
fn grouping_read(locale: []const u8, number: []const u8, way: *Way) !void {
    std.debug.assert(number.len > 0);

    const whole = number[0 .. std.mem.indexOfScalar(u8, number, '.') orelse number.len];
    const last = std.mem.lastIndexOfScalar(u8, whole, ',') orelse {
        fail(locale, "the pattern's number has no grouping", number);
    };
    const before = std.mem.lastIndexOfScalar(u8, whole[0..last], ',');

    way.group_first = @intCast(whole.len - last - 1);
    way.group_rest = if (before) |at| @intCast(last - at - 1) else way.group_first;

    if (way.group_first == 0 or way.group_rest == 0) {
        fail(locale, "the pattern's number has an empty group", number);
    }
}

fn write_way(writer: *std.Io.Writer, key: []const u8, way: Way) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(way.group_first > 0);

    try writer.print("    .{{\n        .code = \"{s}\",\n", .{key});
    try write_text(writer, "decimal", way.decimal);
    try write_text(writer, "group", way.group);
    try write_text(writer, "minus", way.minus);
    try writer.print("        .group_first = {d},\n", .{way.group_first});
    try writer.print("        .group_rest = {d},\n", .{way.group_rest});
    try writer.print("        .group_min = {d},\n", .{way.group_min});
    try write_text(writer, "positive", way.positive);
    try write_text(writer, "negative", way.negative);
    try writer.writeAll("    },\n");
}

/// `.name = "text",` with every byte past ASCII written as a `\u{…}` escape, so a no-break
/// space reads as one.
fn write_text(writer: *std.Io.Writer, name: []const u8, text: []const u8) !void {
    std.debug.assert(name.len > 0);

    try writer.print("        .{s} = \"", .{name});

    const view = try std.unicode.Utf8View.init(text);
    var points = view.iterator();

    while (points.nextCodepoint()) |point| {
        if (point == '"' or point == '\\') {
            try writer.print("\\{u}", .{point});
        } else if (point >= 0x20 and point < 0x7f) {
            try writer.print("{u}", .{point});
        } else {
            try writer.print("\\u{{{x}}}", .{point});
        }
    }

    try writer.writeAll("\",\n");
}
