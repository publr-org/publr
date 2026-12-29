//! `shop-size export`: the catalog as an old shop exports it, for an agent asked to move the
//! shop: `produkty.csv` (a row a product, and one more a variant when it has several, as a
//! WooCommerce export has them: `simple`, `variable`, `variation`), `kategorie.csv` and
//! `strony.csv`. Categories are written as paths (`A > B > C`, `|` between two), images as
//! addresses on the old shop's server (`--address`; `shop-size serve` answers them from the
//! catalog's `media/`), the description as the HTML it was.
const std = @import("std");
const catalog = @import("catalog.zig");
const records = @import("records.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Category = struct {
    key: []const u8,
    parent: ?[]const u8 = null,
    name: []const u8,
    slug: []const u8,
    position: u32,
};

pub fn write(init: std.process.Init, folder: []const u8, out: []const u8, address: []const u8) !u8 {
    std.debug.assert(address.len < 1 << 10);
    std.debug.assert(folder.len < 1 << 12);

    if (folder.len == 0 or out.len == 0 or !std.mem.startsWith(u8, address, "http")) {
        std.debug.print("usage: shop-size export --catalog <folder> --out <folder> " ++
            "--address <http://host:port>\n", .{});
        return 2;
    }

    const io = init.io;
    const arena = init.arena.allocator();
    var categories: std.StringHashMapUnmanaged(Category) = .empty;
    var text: Writer.Allocating = .init(arena);

    try std.Io.Dir.cwd().createDirPath(io, out);
    try text.writer.writeAll("ID,Nazwa,Slug,Rodzic,Pozycja\n");

    for (try records.lines(io, arena, folder, "categories.ndjson")) |line| {
        const category = try std.json.parseFromSliceLeaky(Category, arena, line, .{});

        try categories.put(arena, category.key, category);
        try row(&text.writer, &.{
            category.key[1..],
            category.name,
            category.slug,
            if (category.parent) |parent| parent[1..] else "",
            try std.fmt.allocPrint(arena, "{d}", .{category.position}),
        });
    }

    try save(io, arena, out, "kategorie.csv", text.written());
    try write_products(io, arena, folder, out, address, categories);
    try write_pages(io, arena, folder, out);

    std.debug.print("exported to {s}; images at {s}/ (shop-size serve --folder " ++
        "{s}/media)\n", .{ out, address, folder });

    return 0;
}

const product_head = "ID,Typ,SKU,Nazwa,Rodzic,Opublikowany,Polecany,Opis krótki,Opis," ++
    "Cena,Kategorie,Zdjęcia,Producent,Model,Parametry,Stary adres\n";

fn write_products(
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
    out: []const u8,
    address: []const u8,
    categories: std.StringHashMapUnmanaged(Category),
) !void {
    std.debug.assert(out.len > 0);
    std.debug.assert(categories.count() > 0);

    var text: Writer.Allocating = .init(arena);

    try text.writer.writeAll(product_head);

    for ([_][]const u8{ "products.ndjson", "outsized.ndjson" }) |name| {
        for (try records.lines(io, arena, folder, name)) |line| {
            const product = try std.json.parseFromSliceLeaky(catalog.Product, arena, line, .{});

            try product_rows(arena, &text.writer, product, address, categories);
        }
    }

    try save(io, arena, out, "produkty.csv", text.written());
}

fn product_rows(
    arena: Allocator,
    out: *Writer,
    product: catalog.Product,
    address: []const u8,
    categories: std.StringHashMapUnmanaged(Category),
) !void {
    std.debug.assert(product.variants.len > 0);
    std.debug.assert(address.len > 0);

    const several = product.variants.len > 1;
    const id = try std.fmt.allocPrint(arena, "{d}", .{product.legacy_id});

    const first = product.variants[0];
    const kind = if (several) "variable" else "simple";
    const sku = if (several) "" else first.sku;
    const featured = if (product.featured) "1" else "0";
    const price = if (several) "" else try zloty(arena, first.price.PLN);

    try row(out, &.{
        id,
        kind,
        sku,
        product.title,
        "",
        "1",
        featured,
        product.description,
        product.details,
        price,
        try paths(arena, product.categories, categories),
        try images(arena, product.images, address),
        product.maker,
        product.model,
        try parameters(arena, product.parameters),
        product.legacy_url,
    });

    if (!several) {
        return;
    }

    for (product.variants, 0..) |variant, index| {
        const own_id = try std.fmt.allocPrint(arena, "{s}-{d}", .{ id, index + 1 });
        const variant_price = try zloty(arena, variant.price.PLN);
        // A variation has its id, kind, SKU, name, parent, published, featured and price.
        const blank = [_][]const u8{ "", "", "", "", "", "" };
        const own = [_][]const u8{ own_id, "variation", variant.sku, variant.title, id };
        const rest = [_][]const u8{ "1", "0", "", "", variant_price };
        var fields: [16][]const u8 = undefined;

        @memcpy(fields[0..5], &own);
        @memcpy(fields[5..10], &rest);
        @memcpy(fields[10..16], &blank);
        try row(out, &fields);
    }
}

/// Grosze as the old shop wrote prices: `1234,50`.
fn zloty(arena: Allocator, grosze: u64) ![]const u8 {
    std.debug.assert(grosze < 1 << 60);
    std.debug.assert(grosze % 100 < 100);

    return std.fmt.allocPrint(arena, "{d},{d:0>2}", .{ grosze / 100, grosze % 100 });
}

fn paths(
    arena: Allocator,
    keys: []const []const u8,
    categories: std.StringHashMapUnmanaged(Category),
) ![]const u8 {
    std.debug.assert(keys.len > 0);
    std.debug.assert(categories.count() > 0);

    var out: Writer.Allocating = .init(arena);

    for (keys, 0..) |key, index| {
        var chain: std.ArrayList([]const u8) = .empty;
        var at: ?[]const u8 = key;

        while (at) |one| {
            const category = categories.get(one) orelse break;

            try chain.append(arena, category.name);
            at = category.parent;
        }

        std.mem.reverse([]const u8, chain.items);

        if (index > 0) {
            try out.writer.writeAll(" | ");
        }

        try out.writer.writeAll(try std.mem.join(arena, " > ", chain.items));
    }

    return out.written();
}

fn images(arena: Allocator, list: []const []const u8, address: []const u8) ![]const u8 {
    std.debug.assert(address.len > 0);
    std.debug.assert(list.len < 1 << 16);

    var out: Writer.Allocating = .init(arena);

    for (list, 0..) |path, index| {
        if (index > 0) {
            try out.writer.writeAll(", ");
        }

        try out.writer.print("{s}/{s}", .{ std.mem.trimEnd(u8, address, "/"), path });
    }

    return out.written();
}

fn parameters(arena: Allocator, rows: []const catalog.Parameter) ![]const u8 {
    std.debug.assert(rows.len < 1 << 16);
    std.debug.assert(rows.len == 0 or rows[0].name.len > 0);

    var out: Writer.Allocating = .init(arena);

    for (rows, 0..) |one, index| {
        if (index > 0) {
            try out.writer.writeAll("; ");
        }

        try out.writer.print("{s}: {s}", .{ one.name, one.value });
    }

    return out.written();
}

fn write_pages(io: std.Io, arena: Allocator, folder: []const u8, out: []const u8) !void {
    std.debug.assert(folder.len > 0);
    std.debug.assert(out.len > 0);

    var text: Writer.Allocating = .init(arena);

    try text.writer.writeAll("ID,Tytuł,Slug,Treść\n");

    for (try records.lines(io, arena, folder, "pages.ndjson"), 1..) |line, index| {
        const page = try std.json.parseFromSliceLeaky(struct {
            title: []const u8,
            slug: []const u8,
            body: []const u8,
        }, arena, line, .{
            .ignore_unknown_fields = true,
        });

        try row(&text.writer, &.{
            try std.fmt.allocPrint(arena, "{d}", .{index}), page.title, page.slug, page.body,
        });
    }

    try save(io, arena, out, "strony.csv", text.written());
}

/// One CSV row: a field with a comma, a quote or a line break quoted, its quotes doubled.
fn row(out: *Writer, fields: []const []const u8) !void {
    std.debug.assert(fields.len > 0);
    std.debug.assert(out.buffer.len > 0 or out.end == 0);

    for (fields, 0..) |value, index| {
        if (index > 0) {
            try out.writeByte(',');
        }

        if (std.mem.indexOfAny(u8, value, ",\"\n\r") == null) {
            try out.writeAll(value);
            continue;
        }

        try out.writeByte('"');

        for (value) |char| {
            if (char == '"') {
                try out.writeByte('"');
            }

            try out.writeByte(char);
        }

        try out.writeByte('"');
    }

    try out.writeByte('\n');
}

fn save(
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
    name: []const u8,
    data: []const u8,
) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(data.len > 0);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ folder, name }),
        .data = data,
    });
}

test "a CSV field with a comma, a quote or a line break is quoted" {
    var text: Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();

    try row(&text.writer, &.{ "a", "b,c", "say \"hi\"", "two\nlines" });

    const quoted = "a,\"b,c\",\"say \"\"hi\"\"\",\"two\nlines\"\n";

    try std.testing.expectEqualStrings(quoted, text.written());

    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    try std.testing.expectEqualStrings("12,05", try zloty(state.allocator(), 1205));
}
