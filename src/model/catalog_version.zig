//! Which of a plugin's published versions a Publr installs: every version the marketplace
//! ever published stays listed, each with the Publr it needs, and a Publr takes the newest
//! one it runs, or the one asked for by number.
const std = @import("std");
const plugin_fit = @import("plugin_fit.zig");

pub const versions_max: u32 = 1024;

/// One published version, as the catalog lists it under its plugin's `versions`.
pub const Version = struct {
    version: []const u8,
    /// The built module, relative to the catalog.
    module: []const u8 = "",
    /// Its signed manifest, relative to the catalog.
    manifest: []const u8 = "",
    /// The oldest Publr it runs on; empty for one built before plugins named it.
    minimum_publr: []const u8 = "",
};

/// The version taken, or none: then `needs_publr` is the oldest Publr that runs one of them
/// (empty when the version asked for is not listed at all).
pub const Picked = struct {
    found: ?Version = null,
    needs_publr: []const u8 = "",
};

/// The newest of `versions` that `running` runs, or exactly `wanted` when one is named.
pub fn pick(versions: []const Version, running: []const u8, wanted: []const u8) Picked {
    std.debug.assert(running.len > 0);
    std.debug.assert(versions.len <= versions_max);

    var best: ?Version = null;
    var best_number: std.SemanticVersion = undefined;
    var needs: []const u8 = "";

    for (versions) |candidate| {
        // Dropped error: parsing allocates nothing; a version that is no number is skipped.
        const number = std.SemanticVersion.parse(candidate.version) catch continue;
        const asked = wanted.len == 0 or std.mem.eql(u8, wanted, candidate.version);

        if (!asked) {
            continue;
        }

        if (!plugin_fit.new_enough(candidate.minimum_publr, running)) {
            if (needs.len == 0 or older(candidate.minimum_publr, needs)) {
                needs = candidate.minimum_publr;
            }

            continue;
        }

        if (best == null or number.order(best_number) == .gt) {
            best = candidate;
            best_number = number;
        }
    }

    return if (best) |found| .{
        .found = found,
    } else .{
        .needs_publr = needs,
    };
}

fn older(left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len > 0);
    std.debug.assert(right.len > 0);

    // Dropped error: parsing allocates nothing; one that is no number is never the older.
    const first = std.SemanticVersion.parse(left) catch return false;
    // Dropped error: as above.
    const second = std.SemanticVersion.parse(right) catch return true;

    return first.order(second) == .lt;
}

const listed = [_]Version{
    .{
        .version = "0.2.3",
        .module = "dist/blog/0.2.3.wasm",
        .minimum_publr = "0.9.0",
    },
    .{
        .version = "0.2.4",
        .module = "dist/blog/0.2.4.wasm",
        .minimum_publr = "0.10.0",
    },
    .{
        .version = "0.1.0",
        .module = "dist/blog/0.1.0.wasm",
    },
};

test "a Publr takes the newest version it runs; a newer one waits for a newer Publr" {
    try std.testing.expectEqualStrings("0.2.3", pick(&listed, "0.9.1", "").found.?.version);
    try std.testing.expectEqualStrings("0.2.4", pick(&listed, "0.10.0", "").found.?.version);
    try std.testing.expectEqualStrings("0.2.4", pick(&listed, "0.11.2", "").found.?.version);
}

test "a version asked for by number is taken only if listed and run here" {
    try std.testing.expectEqualStrings("0.1.0", pick(&listed, "0.10.0", "0.1.0").found.?.version);

    const too_new = pick(&listed, "0.9.1", "0.2.4");
    try std.testing.expect(too_new.found == null);
    try std.testing.expectEqualStrings("0.10.0", too_new.needs_publr);

    const missing = pick(&listed, "0.9.1", "9.9.9");
    try std.testing.expect(missing.found == null);
    try std.testing.expectEqualStrings("", missing.needs_publr);
}

test "none runs here: the oldest Publr that runs one is named" {
    const later = [_]Version{
        .{
            .version = "1.0.0",
            .minimum_publr = "0.12.0",
        },
        .{
            .version = "0.9.0",
            .minimum_publr = "0.11.0",
        },
    };
    const picked = pick(&later, "0.10.0", "");

    try std.testing.expect(picked.found == null);
    try std.testing.expectEqualStrings("0.11.0", picked.needs_publr);
    try std.testing.expect(pick(&.{}, "0.10.0", "").found == null);
}
