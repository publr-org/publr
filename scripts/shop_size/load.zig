//! `shop-size load`: a made catalog (`make`) loaded into a new site, or onto a branch of it,
//! through the commands an agent has, in the order the guide asks of one: the site, its
//! plugins and fields, the category tree, the images (one `media sync`), a sample of the
//! products and a product page and a listing shown from it, then the rest, the variants and
//! the pages. Each step is timed; a refusal or out of memory stops the run, naming the step.
const std = @import("std");
const steps = @import("steps.zig");
const setup = @import("setup.zig");
const records = @import("records.zig");
const files = @import("files.zig");
const preview = @import("preview.zig");

/// Products seeded before the page is shown: what the person sees first is built from these.
const sample_size: u32 = 20;

pub const Asked = struct {
    catalog: []const u8,
    /// Where the site is made (its own config folder and `sites/<name>`).
    work: []const u8,
    name: []const u8 = "shop-size-check",
    branch: ?[]const u8 = null,
};

/// What the walk needs of the load: the site and a product and category to preview.
pub const Loaded = struct {
    product_slug: []const u8,
    category_slug: []const u8,
};

pub fn load(run: *steps.Run, asked: Asked) !Loaded {
    std.debug.assert(asked.catalog.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(asked.work));

    _ = try setup.site(run, asked.work, asked.name);

    if (asked.branch) |branch| {
        try setup.branch(run, branch);
    }

    try setup.plugins(run);
    try setup.types(run);

    var names: records.Names = .{
        .terms = try records.terms(run, asked.catalog),
        .media = .empty,
        .renamed = .empty,
    };

    run.begin("media");
    names.renamed = try files.copy(run, asked.catalog);
    try files.sync(run);
    try run.finish();
    run.begin("media ids");
    names.media = try files.ids(run);
    try run.finish();

    const products = try records.lines(run.io, run.arena, asked.catalog, "products.ndjson");
    const shown = try sample(run, asked, products, names);

    try rest(run, asked, products, names);

    return shown;
}

/// The first products, their variants, the shop's pages and the first preview.
fn sample(
    run: *steps.Run,
    asked: Asked,
    products: []const []const u8,
    names: records.Names,
) !Loaded {
    std.debug.assert(products.len > sample_size);
    std.debug.assert(names.terms.count() > 0);

    const path = try seed_path(run, asked, "sample.ndjson");

    _ = try records.write_products(run.io, run.arena, products, .{ 0, sample_size }, names, path);
    try records.seed(run, "sample products", "products.product", path);

    run.begin("sample variants");
    const ids = try records.record_ids(run, "products.product");
    const variants = try seed_path(run, asked, "sample-variants.ndjson");

    _ = try records.write_variants(run.io, run.arena, products[0..sample_size], ids, variants);
    _ = try run.call(&.{ "seed", "--type", "products.variant", "--file", variants, "--publish" });
    try run.finish();

    const first = try std.json.parseFromSliceLeaky(struct {
        slug: []const u8,
        categories: []const []const u8,
    }, run.arena, products[0], .{
        .ignore_unknown_fields = true,
    });
    const shown: Loaded = .{
        .product_slug = first.slug,
        .category_slug = try category_slug(run, asked, first.categories[0]),
    };

    run.begin("first preview");
    try preview.write_app(run);
    try preview.show(run, shown.product_slug, shown.category_slug);
    try run.finish();

    return shown;
}

fn rest(
    run: *steps.Run,
    asked: Asked,
    products: []const []const u8,
    names: records.Names,
) !void {
    std.debug.assert(products.len > sample_size);
    std.debug.assert(names.media.count() > 0);

    const path = try seed_path(run, asked, "products.ndjson");
    const range: [2]u32 = .{ sample_size, @intCast(products.len) };
    const written = try records.write_products(run.io, run.arena, products, range, names, path);

    if (written.images_missing > 0) {
        std.debug.print("{d} image references name a file the library did not take in\n", .{
            written.images_missing,
        });
    }

    try records.seed(run, "products", "products.product", path);

    run.begin("product ids");
    const ids = try records.record_ids(run, "products.product");
    try run.finish();

    const variants = try seed_path(run, asked, "variants.ndjson");
    const remaining = products[sample_size..];

    _ = try records.write_variants(run.io, run.arena, remaining, ids, variants);
    try records.seed(run, "variants", "products.variant", variants);

    const pages = try seed_path(run, asked, "pages.ndjson");

    try records.write_pages(run.io, run.arena, asked.catalog, pages);
    try records.seed(run, "pages", "pages.page", pages);
    try outsized(run, asked, names);
}

/// The one description too long for any limit: refused, and the site answering after it.
fn outsized(run: *steps.Run, asked: Asked, names: records.Names) !void {
    std.debug.assert(names.terms.count() > 0);
    std.debug.assert(asked.catalog.len > 0);

    const lines = try records.lines(run.io, run.arena, asked.catalog, "outsized.ndjson");
    const path = try seed_path(run, asked, "outsized.ndjson");

    _ = try records.write_products(run.io, run.arena, lines, .{ 0, 1 }, names, path);
    run.begin("outsized product");

    const answer = try @import("command.zig").run(run.site, &.{
        "seed", "--type", "products.product", "--file", path, "--publish",
    });

    if (answer.out_of_memory()) {
        return run.fail("the outsized product ran out of memory");
    }

    std.debug.print("outsized product: {s}\n", .{if (answer.code == 0) "taken" else "refused"});
    _ = try run.call(&.{ "record", "list", "--type", "pages.page", "--limit", "1" });
    try run.finish();
}

fn category_slug(run: *steps.Run, asked: Asked, key: []const u8) ![]const u8 {
    std.debug.assert(key.len > 0);
    std.debug.assert(asked.catalog.len > 0);

    for (try records.lines(run.io, run.arena, asked.catalog, "categories.ndjson")) |line| {
        const category = try std.json.parseFromSliceLeaky(struct {
            key: []const u8,
            slug: []const u8,
        }, run.arena, line, .{
            .ignore_unknown_fields = true,
        });

        if (std.mem.eql(u8, category.key, key)) {
            return category.slug;
        }
    }

    return error.CategoryNotInCatalog;
}

/// Where the loader writes a file for `publr seed`: `<work>/seed/<name>`.
fn seed_path(run: *steps.Run, asked: Asked, name: []const u8) ![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(asked.work.len > 0);

    const folder = try std.fs.path.join(run.arena, &.{ asked.work, "seed" });

    try std.Io.Dir.cwd().createDirPath(run.io, folder);

    return std.fs.path.join(run.arena, &.{ folder, name });
}
