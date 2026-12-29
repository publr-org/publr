//! What a real shop looks like, measured on lapkop.pl on 2026-12-17: the crawl of every
//! category listing (`catalog.json`, 4,892 products, 307 categories), the migrated branch's
//! database (2,500 products' fields) and its media folder (11,505 files). Every number the
//! generator draws comes from here; a change says what was measured again.
const std = @import("std");

/// One point of a measured distribution: `fraction` of the values are at most `value`.
pub const Point = struct {
    fraction: f64,
    value: f64,
};

/// A measured distribution, drawn by interpolating between its points.
pub const Quantiles = []const Point;

/// How often each whole count was seen: `weights[n]` items had `n`.
pub const Counts = []const u32;

/// The category tree, per depth from the top: nodes, and how many of them hold children.
pub const Level = struct {
    nodes: u32,
    parents: u32,
};

pub const products: u32 = 4_892;

pub const levels = [_]Level{
    .{
        .nodes = 12,
        .parents = 10,
    },
    .{
        .nodes = 80,
        .parents = 11,
    },
    .{
        .nodes = 152,
        .parents = 20,
    },
    .{
        .nodes = 63,
        .parents = 0,
    },
};

/// Products listed directly in a leaf category (266 leaves, 47 of them empty).
pub const leaf_products = [_]Point{
    .{
        .fraction = 0.0,
        .value = 0,
    },
    .{
        .fraction = 0.177,
        .value = 0,
    },
    .{
        .fraction = 0.25,
        .value = 1,
    },
    .{
        .fraction = 0.40,
        .value = 3,
    },
    .{
        .fraction = 0.50,
        .value = 5,
    },
    .{
        .fraction = 0.60,
        .value = 9,
    },
    .{
        .fraction = 0.75,
        .value = 17,
    },
    .{
        .fraction = 0.85,
        .value = 31,
    },
    .{
        .fraction = 0.90,
        .value = 40,
    },
    .{
        .fraction = 0.95,
        .value = 60,
    },
    .{
        .fraction = 0.99,
        .value = 223,
    },
    .{
        .fraction = 1.0,
        .value = 384,
    },
};

/// Products listed in two categories: 49 of 4,892.
pub const second_category_per_mille: u32 = 10;

/// A product's name, in characters.
pub const title_length = [_]Point{
    .{
        .fraction = 0.0,
        .value = 8,
    },
    .{
        .fraction = 0.10,
        .value = 21,
    },
    .{
        .fraction = 0.50,
        .value = 39,
    },
    .{
        .fraction = 0.90,
        .value = 49,
    },
    .{
        .fraction = 0.999,
        .value = 80,
    },
    .{
        .fraction = 1.0,
        .value = 102,
    },
};

/// A product's description (rich text, HTML), in bytes.
pub const details_bytes = [_]Point{
    .{
        .fraction = 0.0,
        .value = 20,
    },
    .{
        .fraction = 0.10,
        .value = 39,
    },
    .{
        .fraction = 0.25,
        .value = 48,
    },
    .{
        .fraction = 0.50,
        .value = 64,
    },
    .{
        .fraction = 0.55,
        .value = 72,
    },
    .{
        .fraction = 0.60,
        .value = 104,
    },
    .{
        .fraction = 0.70,
        .value = 209,
    },
    .{
        .fraction = 0.80,
        .value = 382,
    },
    .{
        .fraction = 0.90,
        .value = 564,
    },
    .{
        .fraction = 0.95,
        .value = 861,
    },
    .{
        .fraction = 0.99,
        .value = 5_383,
    },
    .{
        .fraction = 0.999,
        .value = 28_486,
    },
    .{
        .fraction = 1.0,
        .value = 45_611,
    },
};

/// The one description the shop's old store held that no limit took: a programmer's list
/// of supported chips (the report of 2026-12-17 was refused it as too long).
pub const outsized_details_bytes: u32 = 668_000;

/// A product's price in złoty; 882 of 4,892 had none shown ("ask for the price").
pub const price_zloty = [_]Point{
    .{
        .fraction = 0.0,
        .value = 0,
    },
    .{
        .fraction = 0.18,
        .value = 0,
    },
    .{
        .fraction = 0.20,
        .value = 9,
    },
    .{
        .fraction = 0.30,
        .value = 16,
    },
    .{
        .fraction = 0.40,
        .value = 25,
    },
    .{
        .fraction = 0.50,
        .value = 29,
    },
    .{
        .fraction = 0.60,
        .value = 49,
    },
    .{
        .fraction = 0.70,
        .value = 79,
    },
    .{
        .fraction = 0.80,
        .value = 129,
    },
    .{
        .fraction = 0.90,
        .value = 249,
    },
    .{
        .fraction = 0.99,
        .value = 1_499,
    },
    .{
        .fraction = 1.0,
        .value = 20_999,
    },
};

/// Images per product, of 2,500 products.
pub const images = [_]u32{ 31, 1088, 1251, 63, 51, 5, 2, 2, 4, 1, 0, 1, 1 };

/// Rows of a product's parameters table (name and value), of 2,500 products.
pub const parameters = [_]u32{ 0, 115, 669, 1051, 407, 251, 3, 0, 2, 0, 1, 0, 0, 1 };

/// Products sold in several variants ("from" prices): 3 of 4,892.
pub const several_variants_per_mille: u32 = 1;

/// Featured on the home page: 6 of 4,892.
pub const featured_per_mille: u32 = 1;

/// The media folder's files by what they are, of 11,505 (with the share of PNG files
/// named `.jpg` that the old store served: about 200 of 5,900 in the report).
pub const Format = enum { jpeg, jpg, webp, png, png_named_jpg };

pub const formats = [_]u32{ 6_648, 4_119, 549, 189, 390 };

/// Image sizes, of 230 sampled files.
pub const Frame = struct {
    width: u32,
    height: u32,
    seen: u32,
};

pub const frames = [_]Frame{
    .{
        .width = 700,
        .height = 467,
        .seen = 172,
    },
    .{
        .width = 623,
        .height = 467,
        .seen = 27,
    },
    .{
        .width = 480,
        .height = 467,
        .seen = 5,
    },
    .{
        .width = 400,
        .height = 266,
        .seen = 5,
    },
    .{
        .width = 763,
        .height = 467,
        .seen = 2,
    },
    .{
        .width = 754,
        .height = 492,
        .seen = 2,
    },
    .{
        .width = 700,
        .height = 476,
        .seen = 2,
    },
    .{
        .width = 760,
        .height = 460,
        .seen = 1,
    },
};

/// Not measured: camera-sized files, so that multi-MiB images are always in the run (Dawid,
/// 2026-12-18: "it should handle multi MiB files without any issues"). Drawn in turn.
pub const big_frames = [_]Frame{
    .{
        .width = 4_000,
        .height = 3_000,
        .seen = 1,
    },
    .{
        .width = 6_000,
        .height = 4_000,
        .seen = 1,
    },
    .{
        .width = 3_000,
        .height = 2_000,
        .seen = 1,
    },
};

/// A drawn value of a measured distribution.
pub fn draw(random: std.Random, points: Quantiles) f64 {
    std.debug.assert(points.len >= 2);
    std.debug.assert(points[0].fraction == 0.0 and points[points.len - 1].fraction == 1.0);

    const fraction = random.float(f64);

    for (points[1..], 1..) |point, index| {
        if (fraction <= point.fraction) {
            const below = points[index - 1];
            const span = point.fraction - below.fraction;
            const along = if (span > 0) (fraction - below.fraction) / span else 0;

            return below.value + along * (point.value - below.value);
        }
    }

    return points[points.len - 1].value;
}

/// A drawn whole count, as often as it was seen.
pub fn pick(random: std.Random, weights: Counts) u32 {
    std.debug.assert(weights.len > 0);

    var total: u64 = 0;

    for (weights) |weight| {
        total += weight;
    }

    std.debug.assert(total > 0);

    var left = random.uintLessThan(u64, total);

    for (weights, 0..) |weight, index| {
        if (left < weight) {
            return @intCast(index);
        }

        left -= weight;
    }

    unreachable;
}

/// True `per_mille` times in a thousand.
pub fn chance(random: std.Random, per_mille: u32) bool {
    std.debug.assert(per_mille <= 1000);

    return random.uintLessThan(u32, 1000) < per_mille;
}

test "draw stays inside the measured range" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();

    for (0..1000) |_| {
        const bytes = draw(random, &details_bytes);

        try std.testing.expect(bytes >= 20 and bytes <= 45_611);
    }
}

test "pick answers only counts that were seen" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();

    for (0..1000) |_| {
        const count = pick(random, &images);

        try std.testing.expect(count <= 12 and count != 10);
    }
}
