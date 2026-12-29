//! `zig build shop-size -- make --out <folder> [--seed <n>] [--scale <x>] [--media <n>]
//! [--pages <n>]`: a shop the size and shape of a real one (lapkop.pl, `shop_size/shape.zig`),
//! made up, the same on every run of the same seed. `--scale` widens lapkop (1.6 by default:
//! ~7,800 products, ~490 categories), `--media` is how many image files they share (3,000),
//! `--pages` how many pages the site has (50), `--big` how many of the files are camera-sized
//! (6: 4000x3000 to 6000x4000, several MiB each). The folder gets the records as `publr seed`
//! reads them and the images under `media/`, as an agent would have them before loading.
const std = @import("std");
const shape = @import("shop_size/shape.zig");
const words = @import("shop_size/words.zig");
const tree = @import("shop_size/tree.zig");
const catalog = @import("shop_size/catalog.zig");
const pictures = @import("shop_size/pictures.zig");
const verbs = @import("shop_size/verbs.zig");

const usage =
    \\usage: shop-size make --out <folder> [--seed <n>] [--scale <x>] [--media <n>]
    \\                      [--pages <n>] [--big <n>]
    \\
;

const scale_max: f64 = 100;
const media_max: u32 = 1_000_000;
const pages_max: u32 = 100_000;

const Asked = struct {
    out: []const u8 = "",
    seed: u64 = 1,
    scale: f64 = 1.6,
    media: u32 = 3_000,
    pages: u32 = 50,
    big: u32 = 6,
};

const Summary = struct {
    seed: u64,
    scale: f64,
    categories: u32,
    products: u32,
    variants: u32,
    pages: u32,
    media_files: u32,
    big_files: u32,
    media_bytes: u64,
    image_references: u32,
    outsized_details_bytes: u32,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const words_given = try init.minimal.args.toSlice(arena);

    std.debug.assert(words_given.len > 0);
    std.debug.assert(words_given.len < 1_000);

    if (words_given.len > 1 and !std.mem.eql(u8, words_given[1], "make")) {
        return verbs.main(init, words_given[1..], &made_with_defaults);
    }

    const asked = parse(words_given[1..]) orelse {
        std.debug.print("{s}{s}", .{ usage, verbs.usage });
        return 2;
    };

    try write_made(init, asked);

    return 0;
}

/// The catalog of seed 1 at the default size, into `out` (`check` makes it so).
fn made_with_defaults(init: std.process.Init, out: []const u8) anyerror!void {
    std.debug.assert(out.len > 0);
    std.debug.assert(scale_max > 0);

    try write_made(init, .{
        .out = out,
    });
}

fn write_made(init: std.process.Init, asked: Asked) !void {
    std.debug.assert(asked.out.len > 0);
    std.debug.assert(asked.media > 0);

    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(init.io, asked.out);

    var out = try cwd.openDir(init.io, asked.out, .{});
    defer out.close(init.io);
    const summary = try make(init, out, asked);
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);

    try std.json.Stringify.value(summary, .{
        .whitespace = .indent_2,
    }, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn parse(given: []const []const u8) ?Asked {
    std.debug.assert(given.len < 1_000);

    if (given.len == 0 or !std.mem.eql(u8, given[0], "make")) {
        return null;
    }

    var asked: Asked = .{};
    var index: u32 = 1;

    while (index + 1 < given.len) : (index += 2) {
        const flag = given[index];
        const value = given[index + 1];

        if (std.mem.eql(u8, flag, "--out")) {
            asked.out = value;
        } else if (std.mem.eql(u8, flag, "--seed")) {
            asked.seed = std.fmt.parseInt(u64, value, 10) catch return null;
        } else if (std.mem.eql(u8, flag, "--scale")) {
            asked.scale = std.fmt.parseFloat(f64, value) catch return null;
        } else if (std.mem.eql(u8, flag, "--media")) {
            asked.media = std.fmt.parseInt(u32, value, 10) catch return null;
        } else if (std.mem.eql(u8, flag, "--big")) {
            asked.big = std.fmt.parseInt(u32, value, 10) catch return null;
        } else if (std.mem.eql(u8, flag, "--pages")) {
            asked.pages = std.fmt.parseInt(u32, value, 10) catch return null;
        } else {
            return null;
        }
    }

    const fits = index == given.len and asked.out.len > 0 and asked.scale > 0 and
        asked.scale <= scale_max and asked.media > 0 and asked.media <= media_max and
        asked.pages <= pages_max and asked.big <= asked.media;

    return if (fits) asked else null;
}

fn make(init: std.process.Init, out: std.Io.Dir, asked: Asked) !Summary {
    std.debug.assert(asked.scale > 0);
    std.debug.assert(asked.media > 0);

    const arena = init.arena.allocator();
    var prng = std.Random.DefaultPrng.init(asked.seed);
    const random = prng.random();
    var slugs: tree.Slugs = .{};
    const categories = try tree.grow(arena, random, asked.scale, &slugs);
    const count: u32 = @intFromFloat(@round(@as(f64, shape.products) * asked.scale));
    var files: catalog.Files = .{
        .wanted = asked.media,
        .big = asked.big,
        .expected = @as(u64, count) * 16 / 10,
    };
    const made: catalog.Made = .{
        .random = random,
        .arena = arena,
        .categories = categories,
        .category_weight = tree.total_weight(categories),
        .slugs = &slugs,
        .files = &files,
    };

    try write_categories(init.io, arena, out, categories);

    const listed = try write_products(init.io, arena, out, made, count);

    while (files.list.items.len < files.wanted) {
        _ = try files.add(arena, random, "bez-produktu");
    }

    try write_outsized(init.io, arena, out, made, count);
    try write_pages(init.io, arena, out, random, &slugs, asked.pages);

    var media = try out.createDirPathOpen(init.io, "media", .{});
    defer media.close(init.io);
    const media_bytes = try pictures.write(init.io, init.gpa, random, media, files.list.items);

    return .{
        .seed = asked.seed,
        .scale = asked.scale,
        .categories = @intCast(categories.len),
        .products = count,
        .variants = listed.variants,
        .pages = asked.pages,
        .media_files = @intCast(files.list.items.len),
        .big_files = asked.big,
        .media_bytes = media_bytes,
        .image_references = listed.images,
        .outsized_details_bytes = shape.outsized_details_bytes,
    };
}

fn write_categories(
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    categories: []const tree.Category,
) !void {
    std.debug.assert(categories.len > 0);

    var text: std.Io.Writer.Allocating = .init(arena);

    for (categories) |category| {
        try catalog.line(&text.writer, .{
            .key = try std.fmt.allocPrint(arena, "c{d}", .{category.key}),
            .parent = if (category.parent) |parent|
                try std.fmt.allocPrint(arena, "c{d}", .{parent})
            else
                null,
            .name = category.name,
            .slug = category.slug,
            .position = category.position,
        });
    }

    std.debug.assert(text.written().len > 0);

    try out.writeFile(io, .{
        .sub_path = "categories.ndjson",
        .data = text.written(),
    });
}

const Listed = struct {
    variants: u32 = 0,
    images: u32 = 0,
};

fn write_products(
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    made: catalog.Made,
    count: u32,
) !Listed {
    std.debug.assert(count > 0);

    var text: std.Io.Writer.Allocating = .init(arena);
    var listed: Listed = .{};

    for (0..count) |index| {
        const product = try catalog.product(made, @intCast(index));

        listed.variants += @intCast(product.variants.len);
        listed.images += @intCast(product.images.len);
        try catalog.line(&text.writer, product);
    }

    std.debug.assert(listed.variants >= count);

    try out.writeFile(io, .{
        .sub_path = "products.ndjson",
        .data = text.written(),
    });

    return listed;
}

fn write_outsized(
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    made: catalog.Made,
    count: u32,
) !void {
    std.debug.assert(count > 0);

    var product = try catalog.product(made, count);
    var details: std.Io.Writer.Allocating = .init(arena);
    var text: std.Io.Writer.Allocating = .init(arena);

    try words.chip_list(made.random, &details.writer, shape.outsized_details_bytes);
    product.details = details.written();
    try catalog.line(&text.writer, product);

    std.debug.assert(product.details.len >= shape.outsized_details_bytes);

    try out.writeFile(io, .{
        .sub_path = "outsized.ndjson",
        .data = text.written(),
    });
}

const page_titles = [_][]const u8{
    "O nas",    "Kontakt", "Regulamin",
    "Polityka prywatności",
    "Dostawa",  "Zwroty",  "Gwarancja",
    "Serwis",
    "Płatności",
    "Poradnik",
};

/// The pages are not measured (lapkop has four): a site's own pages and guides, as asked.
fn write_pages(
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    random: std.Random,
    slugs: *tree.Slugs,
    count: u32,
) !void {
    std.debug.assert(count <= pages_max);

    var text: std.Io.Writer.Allocating = .init(arena);

    for (0..count) |index| {
        const title = if (index < page_titles.len)
            page_titles[index]
        else
            try std.fmt.allocPrint(arena, "Poradnik {d}", .{index - page_titles.len + 2});
        var body: std.Io.Writer.Allocating = .init(arena);

        try words.details(random, &body.writer, title, 1_000 + random.uintLessThan(u32, 7_000));
        try catalog.line(&text.writer, .{
            .key = try std.fmt.allocPrint(arena, "g{d}", .{index}),
            .title = title,
            .slug = try slugs.take(arena, title),
            .body = body.written(),
        });
    }

    try out.writeFile(io, .{
        .sub_path = "pages.ndjson",
        .data = text.written(),
    });
}

test {
    _ = verbs;
    _ = @import("shop_size/command.zig");
    _ = @import("shop_size/server.zig");
    _ = @import("shop_size/http.zig");
    _ = @import("shop_size/crawl.zig");
    _ = @import("shop_size/setup.zig");
    _ = @import("shop_size/export.zig");
    _ = @import("shop_size/files_server.zig");
    _ = @import("shop_size/score.zig");
    _ = @import("shop_size/merging.zig");
    _ = shape;
    _ = words;
    _ = tree;
    _ = pictures;
}
