//! Writes `src/publr/model/currency_symbols.zig`: each currency's symbol by the page's
//! language, from the Unicode CLDR, the data browsers' `Intl.NumberFormat` and ICU write
//! money with (`currencyDisplay: "symbol"`).
//!
//! The data is cldr-json 49.0.0 (CLDR 49), `cldr-numbers-full/main/<locale>/currencies.json`,
//! each currency's `symbol` (not the narrow one: `zł` is the narrow symbol everywhere, the
//! symbol only in Polish). The files are resolved: each locale's holds what it inherits.
//! Fetch the locales named in `languages` below into one folder, then run, from publr:
//!
//!   u=https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json
//!   for l in en en-GB en-AU en-CA en-NZ en-IN en-IE fr-CA es-MX pt pt-PT bg cs da de el es \
//!     et fi fr hr hu id it lt lv nb nl nn no pl ro ru sk sl sr sv tr uk vi; do
//!     mkdir -p <cldr>/$l
//!     curl -sfo <cldr>/$l/currencies.json $u/cldr-numbers-full/main/$l/currencies.json
//!   done
//!   zig run --dep currency -Mroot=scripts/currency_symbols.zig \
//!     -Mcurrency=src/publr/model/currency.zig -- <cldr> src/publr/model/currency_symbols.zig
//!   zig fmt src/publr/model/currency_symbols.zig
//!
//! Only the currencies core lists (`currency.all`) and the languages money is written in
//! (`money.zig` `ways`, and English) are kept, and of those only a symbol that differs from
//! the currency's code. A region (`en-GB`) keeps only what differs from its language.
const std = @import("std");
const currency = @import("currency");

const cldr_version = "49.0.0";
const file_bytes_max: u32 = 1 << 20;
/// The longest symbol a site's entry may hold (`money.symbol_len_max`).
const symbol_len_max: u32 = 8;
/// Pairs are packed into lines of up to this many bytes.
const line_len_max: u32 = 88;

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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const arguments = try init.minimal.args.toSlice(arena);

    std.debug.assert(languages.len > 0);
    std.debug.assert(currency.all.len > 100);

    if (arguments.len != 3) {
        std.debug.print("usage: currency_symbols <cldr folder> <out file>\n", .{});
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
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = arguments[2],
        .data = out.written(),
    });
}

const header =
    \\//! Each currency's symbol by the page's language, from CLDR
++ " " ++ cldr_version ++ "\n" ++
    \\//! (`cldr-numbers-full`, each currency's `symbol`). Written by
    \\//! `scripts/currency_symbols.zig`, which says how to run it again; not edited by hand.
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

    const path = try std.fmt.allocPrint(arena, "{s}/{s}/currencies.json", .{ folder, locale });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit);
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const listed = tree.object.get("main").?.object.get(locale).?.object.get("numbers").?
        .object.get("currencies").?.object;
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
