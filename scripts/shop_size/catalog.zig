//! The shop's records, one JSON object a line, in the shape `publr seed --file` reads once
//! the loader has put ids for the keys: `categories.ndjson`, `products.ndjson` (each with
//! its variants), `pages.ndjson`, and `outsized.ndjson` with the one description too long
//! for any limit. Images are named by their path under `media/`, filled in by `pictures.zig`.
const std = @import("std");
const shape = @import("shape.zig");
const words = @import("words.zig");
const tree = @import("tree.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const media_folder = "zdjecia";
/// Where the old store served a product, as its migrated record keeps it.
const legacy_address = "https://stary-sklep.example/{s}";

/// One image file the products name; `pictures.zig` writes its bytes.
pub const File = struct {
    path: []const u8,
    format: shape.Format,
    frame: shape.Frame,
};

pub const Files = struct {
    list: std.ArrayList(File) = .empty,
    wanted: u32,
    /// The first files made are this many camera-sized ones (`shape.big_frames`).
    big: u32 = 0,
    /// Images all products are expected to name together, so new files spread over them.
    expected: u64,

    fn named(files: *Files, arena: Allocator, random: std.Random, slug: []const u8) ![]const u8 {
        std.debug.assert(files.wanted > 0);
        std.debug.assert(files.list.items.len <= files.wanted);

        const room = files.wanted - files.list.items.len;
        const fresh = room > 0 and (files.list.items.len == 0 or
            random.uintLessThan(u64, files.expected) < files.wanted);

        if (!fresh) {
            return files.list.items[random.uintLessThan(usize, files.list.items.len)].path;
        }

        return files.add(arena, random, slug);
    }

    pub fn add(files: *Files, arena: Allocator, random: std.Random, slug: []const u8) ![]const u8 {
        std.debug.assert(slug.len > 0);

        const index: u32 = @intCast(files.list.items.len);
        const big = index < files.big;
        const drawn: shape.Format = @fromBackingInt(@intCast(shape.pick(random, &shape.formats)));
        const format: shape.Format = if (big) (if (index % 2 == 0) .jpeg else .png) else drawn;
        const extension = switch (format) {
            .jpeg => "jpeg",
            .jpg, .png_named_jpg => "jpg",
            .webp => "webp",
            .png => "png",
        };
        const path = try std.fmt.allocPrint(arena, "{s}/{d:0>7}_{s}.{s}", .{
            media_folder,
            100_000 + files.list.items.len,
            slug[0..@min(slug.len, 40)],
            extension,
        });

        try files.list.append(arena, .{
            .path = path,
            .format = format,
            .frame = if (big) shape.big_frames[index % shape.big_frames.len] else frame(random),
        });

        std.debug.assert(files.list.items.len <= files.wanted);

        return path;
    }
};

fn frame(random: std.Random) shape.Frame {
    var seen: [shape.frames.len]u32 = undefined;

    for (shape.frames, 0..) |measured, index| {
        seen[index] = measured.seen;
    }

    const picked = shape.frames[shape.pick(random, &seen)];

    std.debug.assert(picked.width > 0 and picked.height > 0);

    return picked;
}

pub const Price = struct {
    PLN: u64,
};

pub const Variant = struct {
    title: []const u8,
    sku: []const u8,
    price: Price,
};

pub const Parameter = struct {
    name: []const u8,
    value: []const u8,
};

pub const Product = struct {
    key: []const u8,
    title: []const u8,
    slug: []const u8,
    description: []const u8,
    details: []const u8,
    maker: []const u8,
    model: []const u8,
    parameters: []const Parameter,
    legacy_id: u32,
    legacy_url: []const u8,
    featured: bool,
    categories: []const []const u8,
    images: []const []const u8,
    variants: []const Variant,
};

const parameter_names = [_][]const u8{
    "Producent", "Model",
    "Napięcie",
    "Prąd",
    "Średnica",
    "Waga",      "Stan",
    "Gwarancja", "Kod",
    "Rozmiar",
};

pub const Made = struct {
    random: std.Random,
    arena: Allocator,
    categories: []const tree.Category,
    category_weight: u64,
    slugs: *tree.Slugs,
    files: *Files,
};

pub fn product(made: Made, index: u32) !Product {
    std.debug.assert(made.categories.len > 0);
    std.debug.assert(made.category_weight > 0);

    const random = made.random;
    var name: std.Io.Writer.Allocating = .init(made.arena);
    var details: std.Io.Writer.Allocating = .init(made.arena);
    var model_buffer: [16]u8 = undefined;
    const length: u32 = @intFromFloat(shape.draw(random, &shape.title_length));

    try words.title(random, &name.writer, @max(length, 8));

    const title = name.written();
    const slug = try made.slugs.take(made.arena, title);
    const model = try made.arena.dupe(u8, words.code(random, &model_buffer));
    const bytes: u32 = @intFromFloat(shape.draw(random, &shape.details_bytes));

    try words.details(random, &details.writer, title, bytes);

    return .{
        .key = try std.fmt.allocPrint(made.arena, "p{d}", .{index}),
        .title = title,
        .slug = slug,
        .description = title,
        .details = details.written(),
        .maker = words.makers[random.uintLessThan(u32, words.makers.len)],
        .model = model,
        .parameters = try parameters(made, model),
        .legacy_id = 1_000 + index,
        .legacy_url = try std.fmt.allocPrint(made.arena, legacy_address, .{slug}),
        .featured = shape.chance(random, shape.featured_per_mille),
        .categories = try filed(made),
        .images = try images(made, slug),
        .variants = try variants(made, title, model),
    };
}

fn parameters(made: Made, model: []const u8) ![]const Parameter {
    std.debug.assert(model.len > 0);

    const count = shape.pick(made.random, &shape.parameters);
    const rows = try made.arena.alloc(Parameter, count);
    var buffer: [16]u8 = undefined;

    for (rows, 0..) |*row, index| {
        row.* = .{
            .name = parameter_names[index % parameter_names.len],
            .value = if (index == 1) model else try made.arena.dupe(
                u8,
                words.code(made.random, &buffer),
            ),
        };
    }

    std.debug.assert(rows.len == count);

    return rows;
}

fn filed(made: Made) ![]const []const u8 {
    std.debug.assert(made.category_weight > 0);

    const two = shape.chance(made.random, shape.second_category_per_mille);
    const keys = try made.arena.alloc([]const u8, if (two) 2 else 1);

    for (keys) |*key| {
        const leaf = tree.leaf(made.random, made.categories, made.category_weight);

        key.* = try std.fmt.allocPrint(made.arena, "c{d}", .{leaf});
    }

    std.debug.assert(keys.len >= 1);

    return keys;
}

fn images(made: Made, slug: []const u8) ![]const []const u8 {
    std.debug.assert(slug.len > 0);

    const count = shape.pick(made.random, &shape.images);
    const paths = try made.arena.alloc([]const u8, count);

    for (paths) |*path| {
        path.* = try made.files.named(made.arena, made.random, slug);
    }

    std.debug.assert(paths.len == count);

    return paths;
}

fn variants(made: Made, title: []const u8, model: []const u8) ![]const Variant {
    std.debug.assert(title.len > 0);
    std.debug.assert(model.len > 0);

    const several = shape.chance(made.random, shape.several_variants_per_mille);
    const count: u32 = if (several) 2 + made.random.uintLessThan(u32, 3) else 1;
    const list = try made.arena.alloc(Variant, count);

    for (list, 0..) |*variant, index| {
        const zloty = shape.draw(made.random, &shape.price_zloty);

        variant.* = .{
            .title = if (count == 1) title else try std.fmt.allocPrint(
                made.arena,
                "{s} ({d})",
                .{ title, index + 1 },
            ),
            .sku = try std.fmt.allocPrint(made.arena, "{s}-{d}", .{ model, index + 1 }),
            .price = .{
                .PLN = @intFromFloat(@round(zloty) * 100),
            },
        };
    }

    std.debug.assert(list.len == count);

    return list;
}

/// One object a line, as `publr seed --file` reads it.
pub fn line(out: *Writer, value: anytype) !void {
    std.debug.assert(out.buffer.len > 0 or out.end == 0);

    try std.json.Stringify.value(value, .{}, out);
    try out.writeByte('\n');
}
