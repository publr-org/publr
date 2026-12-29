//! The catalog's records put in through `publr`: the category tree one term at a time (a
//! term names its parent by id), then the products, their variants and the pages as files
//! for `publr seed`, each written with the ids the site gave what it names.
const std = @import("std");
const catalog = @import("catalog.zig");
const steps = @import("steps.zig");
const setup = @import("setup.zig");

const Allocator = std.mem.Allocator;
pub const Ids = std.StringHashMapUnmanaged([]const u8);

const lines_bytes_max: u64 = 1 << 30;
/// A page of `record list` or `media list`.
pub const page_size: u32 = 200;

const Category = struct {
    key: []const u8,
    parent: ?[]const u8 = null,
    name: []const u8,
    slug: []const u8,
    position: u32,
};

/// The lines of `<catalog>/<name>`, one JSON object each.
pub fn lines(
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
    name: []const u8,
) ![]const []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(folder.len > 0);

    const path = try std.fs.path.join(arena, &.{ folder, name });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(lines_bytes_max));
    var list: std.ArrayList([]const u8) = .empty;
    var each = std.mem.tokenizeScalar(u8, text, '\n');

    while (each.next()) |line| try list.append(arena, line);

    std.debug.assert(list.items.len <= text.len);

    return list.items;
}

/// Every category a term, parents first (the file lists them so), each published.
pub fn terms(run: *steps.Run, folder: []const u8) !Ids {
    std.debug.assert(folder.len > 0);
    std.debug.assert(run.site.folder.len > 0);

    var ids: Ids = .empty;

    run.begin("terms");

    for (try lines(run.io, run.arena, folder, "categories.ndjson")) |line| {
        const category = try std.json.parseFromSliceLeaky(Category, run.arena, line, .{});
        const document = try std.json.Stringify.valueAlloc(run.arena, .{
            .name = category.name,
            .slug = category.slug,
            .position = category.position,
        }, .{});
        var words: std.ArrayList([]const u8) = .empty;

        try words.appendSlice(run.arena, &.{
            "term", "create", "--taxonomy", "category", "--document", document,
        });

        if (category.parent) |parent| {
            const id = ids.get(parent) orelse return run.fail("a category before its parent");

            try words.appendSlice(run.arena, &.{ "--parent", id });
        }

        const made = try run.call(words.items);
        const id = setup.field_of(run.arena, made.stdout, "id") orelse
            return run.fail("term create answered no id");

        _ = try run.call(&.{ "term", "publish", "--id", id });
        try ids.put(run.arena, category.key, id);
    }

    try run.finish();

    std.debug.assert(ids.count() > 0);

    return ids;
}

/// `publr seed --type <type> --file <path> --publish`, as its own step.
pub fn seed(run: *steps.Run, name: []const u8, kind: []const u8, path: []const u8) !void {
    std.debug.assert(kind.len > 0);
    std.debug.assert(path.len > 0);

    run.begin(name);
    _ = try run.call(&.{ "seed", "--type", kind, "--file", path, "--publish" });
    try run.finish();
}

/// What a catalog product becomes on the site: its categories and images by id.
const Seeded = struct {
    title: []const u8,
    slug: []const u8,
    description: []const u8,
    details: []const u8,
    maker: []const u8,
    model: []const u8,
    parameters: []const catalog.Parameter,
    legacy_id: u32,
    legacy_url: []const u8,
    featured: bool,
    category: []const []const u8,
    images: []const []const u8,
};

pub const Written = struct {
    products: u32 = 0,
    /// Images a product names that the library did not take in (skipped by `media sync`).
    images_missing: u32 = 0,
};

/// Products `from` to `to` of `products` as `publr seed` reads them, into `path`.
pub fn write_products(
    io: std.Io,
    arena: Allocator,
    products: []const []const u8,
    range: [2]u32,
    names: Names,
    path: []const u8,
) !Written {
    std.debug.assert(range[0] <= range[1]);
    std.debug.assert(range[1] <= products.len);

    var text: std.Io.Writer.Allocating = .init(arena);
    var written: Written = .{};

    for (products[range[0]..range[1]]) |line| {
        const product = try std.json.parseFromSliceLeaky(catalog.Product, arena, line, .{});
        var images: std.ArrayList([]const u8) = .empty;
        var category: std.ArrayList([]const u8) = .empty;

        for (product.images) |image| {
            if (names.media.get(names.renamed.get(image) orelse image)) |id| {
                try images.append(arena, id);
            } else {
                written.images_missing += 1;
            }
        }

        for (product.categories) |key| try category.append(arena, names.terms.get(key).?);

        try catalog.line(&text.writer, seeded(product, category.items, images.items));
        written.products += 1;
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = text.written(),
    });

    return written;
}

fn seeded(
    product: catalog.Product,
    category: []const []const u8,
    images: []const []const u8,
) Seeded {
    std.debug.assert(product.title.len > 0);
    std.debug.assert(category.len > 0);

    return .{
        .title = product.title,
        .slug = product.slug,
        .description = product.description,
        .details = product.details,
        .maker = product.maker,
        .model = product.model,
        .parameters = product.parameters,
        .legacy_id = product.legacy_id,
        .legacy_url = product.legacy_url,
        .featured = product.featured,
        .category = category,
        .images = images,
    };
}

/// The ids the site gave: terms by category key, media by path, a file renamed on the way
/// in by its catalog path.
pub const Names = struct {
    terms: Ids,
    media: Ids,
    renamed: Ids,
};

/// Every product's variants, naming it by the id the site gave its slug (`ids`).
pub fn write_variants(
    io: std.Io,
    arena: Allocator,
    products: []const []const u8,
    ids: Ids,
    path: []const u8,
) !u32 {
    std.debug.assert(products.len > 0);
    std.debug.assert(path.len > 0);

    var text: std.Io.Writer.Allocating = .init(arena);
    var count: u32 = 0;

    for (products) |line| {
        const product = try std.json.parseFromSliceLeaky(catalog.Product, arena, line, .{});
        const id = ids.get(product.slug) orelse return error.ProductNotSeeded;

        for (product.variants) |variant| {
            try catalog.line(&text.writer, .{
                .title = variant.title,
                .sku = variant.sku,
                .price = variant.price,
                .product = id,
            });
            count += 1;
        }
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = text.written(),
    });

    return count;
}

const Page = struct {
    title: []const u8,
    slug: []const u8,
    body: []const u8,
};

pub fn write_pages(io: std.Io, arena: Allocator, folder: []const u8, path: []const u8) !void {
    std.debug.assert(folder.len > 0);
    std.debug.assert(path.len > 0);

    var text: std.Io.Writer.Allocating = .init(arena);

    for (try lines(io, arena, folder, "pages.ndjson")) |line| {
        const page = try std.json.parseFromSliceLeaky(Page, arena, line, .{
            .ignore_unknown_fields = true,
        });

        try catalog.line(&text.writer, page);
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = text.written(),
    });
}

/// Every record of `kind` by its slug, read a page at a time (`record list`), in the open
/// step.
pub fn record_ids(run: *steps.Run, kind: []const u8) !Ids {
    std.debug.assert(kind.len > 0);
    std.debug.assert(run.open != null);

    var ids: Ids = .empty;
    var offset: u32 = 0;

    while (true) : (offset += page_size) {
        const at = try std.fmt.allocPrint(run.arena, "{d}", .{offset});
        const answer = try run.call(&.{
            "record",
            "list",
            "--type",
            kind,
            "--order",
            "created_asc",
            "--limit",
            "200",
            "--offset",
            at,
        });
        const page = std.json.parseFromSliceLeaky(Listed, run.arena, answer.stdout, .{
            .ignore_unknown_fields = true,
        }) catch return run.fail("record list answered no records");

        for (page.records) |record| try ids.put(run.arena, record.slug orelse continue, record.id);

        if (page.records.len < page_size) {
            break;
        }
    }

    std.debug.assert(offset % page_size == 0);

    return ids;
}

const Listed = struct {
    records: []const struct {
        id: []const u8,
        slug: ?[]const u8 = null,
    },
};
