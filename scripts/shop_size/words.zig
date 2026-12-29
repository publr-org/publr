//! The words a Polish parts shop is written in: names, model codes, descriptions and pages,
//! made up from lapkop's vocabulary so that nothing in the catalog is a real product.
const std = @import("std");

const Writer = std.Io.Writer;

pub const kinds = [_][]const u8{
    "UKŁAD BGA",
    "UKŁAD SMD",
    "ZASILACZ",
    "MATRYCA",
    "KLAWIATURA",
    "WENTYLATOR",
    "BATERIA",
    "TAŚMA",
    "GNIAZDO",
    "KULE BGA",
    "TOPNIK",
    "TUBA CO2",
    "SOCZEWKA",
    "LUSTRO",
    "ODBIORNIK GNSS",
    "TYCZKA",
    "STATYW",
    "PŁYTA GŁÓWNA",
    "PROCESOR",
    "PAMIĘĆ",
    "ZŁĄCZE",
    "ŚWIETLÓWKA CCFL",
    "CHWYTAK",
    "KONTROLER",
    "PROGRAMATOR",
};

pub const makers = [_][]const u8{
    "INTEL",  "NVIDIA",  "ATI",   "AMD",      "DELL",  "HP",      "ACER",
    "ASUS",   "LENOVO",  "APPLE", "TRIMBLE",  "LEICA", "SAMSUNG", "TOSHIBA",
    "SONY",   "WINBOND", "SMSC",  "ENE",      "ITE",   "REALTEK", "MACRONIX",
    "AMTECH", "LITEON",  "DELTA", "INTERSIL", "TI",    "AUO",     "MINIX",
};

const qualifiers = [_][]const u8{
    "NOWY",      "ORYGINALNY", "REFURBISHED", "KLASY A", "KLASY B",   "DO LAPTOPA",
    "19V 3,42A", "15,6\"",     "0,6 mm",      "10 g",    "ZAMIENNIK", "Z PRZEWODEM",
};

const groups = [_][]const u8{
    "Układy BGA",
    "Układy SMD",
    "Części serwisowe",
    "Geodezja",
    "Plotery laserowe",
    "Zasilacze",
    "Matryce",
    "Klawiatury",
    "Narzędzia",
    "Chemia serwisowa",
    "Laptopy",
    "Fotopułapki",
};

const sentences = [_][]const u8{
    "12 MIESIĘCY GWARANCJI!!!",
    "PRZEWÓD ZASILAJĄCY GRATIS!",
    "Wejście: 100-240 V",
    "Wyjście: 19 V, 3,42 A",
    "Produkt nowy, w oryginalnym opakowaniu.",
    "Wysyłka w ciągu 24 godzin od zaksięgowania wpłaty.",
    "Przed zakupem prosimy o sprawdzenie zgodności oznaczeń.",
    "Układ fabrycznie nowy, kulki ołowiowe.",
    "Odpowiedniki:",
    "Parametry:",
};

/// A model code: capital letters and digits, as parts are marked (`LE82PM965`).
pub fn code(random: std.Random, buffer: []u8) []const u8 {
    std.debug.assert(buffer.len >= 12);

    const alphabet = "ABCDEFGHJKLMNPRSTUVWXYZ0123456789";
    const len = 4 + random.uintLessThan(u32, 9);

    for (buffer[0..len]) |*letter| {
        letter.* = alphabet[random.uintLessThan(u32, alphabet.len)];
    }

    std.debug.assert(len <= buffer.len);

    return buffer[0..len];
}

/// A product's name of about `length` characters: kind, maker, codes, details.
pub fn title(random: std.Random, out: *Writer, length: u32) !void {
    std.debug.assert(length > 0);
    std.debug.assert(out.end == 0);

    var buffer: [16]u8 = undefined;

    if (random.boolean()) {
        try out.writeAll(qualifiers[random.uintLessThan(u32, 2)]);
        try out.writeByte(' ');
    }

    try out.writeAll(kinds[random.uintLessThan(u32, kinds.len)]);
    try out.writeByte(' ');
    try out.writeAll(makers[random.uintLessThan(u32, makers.len)]);

    while (out.end < length) {
        try out.writeByte(' ');

        if (random.uintLessThan(u32, 4) == 0) {
            try out.writeAll(qualifiers[random.uintLessThan(u32, qualifiers.len)]);
        } else {
            try out.writeAll(code(random, &buffer));
        }
    }
}

/// A category's name at `depth` (1 at the top): groups, then makers, then series and models.
pub fn category(random: std.Random, out: *Writer, depth: u32) !void {
    std.debug.assert(depth >= 1 and depth <= 4);
    std.debug.assert(out.end == 0);

    var buffer: [16]u8 = undefined;

    switch (depth) {
        1 => try out.writeAll(groups[random.uintLessThan(u32, groups.len)]),
        2 => try out.writeAll(makers[random.uintLessThan(u32, makers.len)]),
        3 => try out.print("Seria {s}", .{code(random, &buffer)[0..4]}),
        else => try out.print("Model {s}", .{code(random, &buffer)}),
    }
}

/// The address form of a name: lowercase ASCII letters, digits and single hyphens.
pub fn slug(out: *Writer, name: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.unicode.utf8ValidateSlice(name));

    var view = std.unicode.Utf8View.initUnchecked(name);
    var points = view.iterator();
    var hyphen = true;

    while (points.nextCodepoint()) |point| {
        const letter = plain(point);

        if (letter == 0) {
            if (!hyphen) {
                try out.writeByte('-');
                hyphen = true;
            }

            continue;
        }

        try out.writeByte(letter);
        hyphen = false;
    }

    if (hyphen and out.end > 0) {
        out.end -= 1;
    }
}

fn plain(point: u21) u8 {
    std.debug.assert(point <= 0x10ffff);

    const letter: u8 = switch (point) {
        'a'...'z', '0'...'9' => @intCast(point),
        'A'...'Z' => @intCast(point + 32),
        'ą', 'Ą' => 'a',
        'ć', 'Ć' => 'c',
        'ę', 'Ę' => 'e',
        'ł', 'Ł' => 'l',
        'ń', 'Ń' => 'n',
        'ó', 'Ó' => 'o',
        'ś', 'Ś' => 's',
        'ź', 'ż', 'Ź', 'Ż' => 'z',
        else => 0,
    };

    std.debug.assert(letter == 0 or std.ascii.isAlphanumeric(letter));

    return letter;
}

/// A description of about `bytes` bytes of HTML: paragraphs, then a list and, when long, a
/// table of parameters, as the old store's descriptions were written.
pub fn details(random: std.Random, out: *Writer, name: []const u8, bytes: u32) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes > 0);

    try out.print("<p>{s}</p>", .{name});

    while (out.end < bytes) {
        const left = bytes - @as(u32, @intCast(out.end));

        if (left > 2_000 and random.uintLessThan(u32, 3) == 0) {
            try table(random, out, @min(left, 20_000));
        } else if (left > 300 and random.boolean()) {
            try list(random, out);
        } else {
            try out.print("<p>{s}</p>", .{sentences[random.uintLessThan(u32, sentences.len)]});
        }
    }
}

fn list(random: std.Random, out: *Writer) !void {
    std.debug.assert(sentences.len > 4);

    const items = 2 + random.uintLessThan(u32, 5);
    var buffer: [16]u8 = undefined;

    try out.writeAll("<ul>");

    for (0..items) |_| {
        try out.print("<li><strong>{s}</strong> {s}</li>", .{
            makers[random.uintLessThan(u32, makers.len)],
            code(random, &buffer),
        });
    }

    try out.writeAll("</ul>");

    std.debug.assert(items >= 2);
}

fn table(random: std.Random, out: *Writer, bytes: u32) !void {
    std.debug.assert(bytes > 0);

    const start: u32 = @intCast(out.end);
    var buffer: [16]u8 = undefined;

    try out.writeAll("<table><tbody>");

    while (out.end - start < bytes) {
        try out.print("<tr><td>{s}</td><td>{s}</td></tr>", .{
            makers[random.uintLessThan(u32, makers.len)],
            code(random, &buffer),
        });
    }

    try out.writeAll("</tbody></table>");

    std.debug.assert(out.end > start);
}

/// The outsized description: the list of every chip a programmer supports.
pub fn chip_list(random: std.Random, out: *Writer, bytes: u32) !void {
    std.debug.assert(bytes > 1_000);
    std.debug.assert(out.end == 0);

    var buffer: [16]u8 = undefined;

    try out.writeAll("<p>PROGRAMATOR UNIWERSALNY</p><p>Obsługiwane układy:</p><p>");

    while (out.end < bytes) {
        try out.print("{s} {s}, ", .{
            makers[random.uintLessThan(u32, makers.len)],
            code(random, &buffer),
        });
    }

    try out.writeAll("</p>");
}

test "slug keeps letters and digits and folds Polish ones" {
    var buffer: [64]u8 = undefined;
    var out: Writer = .fixed(&buffer);

    try slug(&out, "UKŁAD BGA Żółć 15,6\" -");
    try std.testing.expectEqualStrings("uklad-bga-zolc-15-6", out.buffered());
}

test "a title is at least as long as asked" {
    var prng = std.Random.DefaultPrng.init(3);
    var buffer: [256]u8 = undefined;
    var out: Writer = .fixed(&buffer);

    try title(prng.random(), &out, 40);
    try std.testing.expect(out.end >= 40);
}
