//! The site's languages as its addresses: a page under a language's address (`/pl/about`)
//! is the app's `/about` read in that language, and every root path it writes keeps the
//! address. The main language has none. A site without languages has no places at all.
const std = @import("std");
const model = @import("../../model.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const identity_module = @import("../rest/identity.zig");

const Project = @import("../../server/project.zig").Project;
const Target = Project.Target;
const Place = model.dimension.Place;

/// The site's languages as one read of their list answers them: a request reads them once and
/// hands them on.
pub const Languages = struct {
    /// Every language's place, the main one first; empty on a site without languages, whatever
    /// other dimensions it has (an A/B test's values have no pages of their own).
    places: []const Place,
    /// Whether a visitor's first page goes to their browser's language, the one they read
    /// kept in a cookie.
    detected: bool,

    /// The target as the language it is under: its address taken off the path.
    pub fn locate(all: Languages, target: Target) Target {
        std.debug.assert(target.path.len > 0);
        std.debug.assert(target.place.address.len == 0);

        var located = target;

        for (all.places) |place| {
            if (place.address.len < 2) {
                located.place = if (place.code.len == 0) place else located.place;

                continue;
            }

            if (model.dimension.beneath(place.address, target.path)) |rest| {
                located.path = rest;
                located.place = place;

                return located;
            }
        }

        return located;
    }
};

pub fn read(project: *const Project, arena: std.mem.Allocator) !Languages {
    std.debug.assert(project.connection.transaction_depth == 0);

    var ctx = identity_module.context(project, arena, .anonymous);
    const listed = try site_dimensions.addressed_list(&ctx);
    const out = try arena.alloc(Place, listed.values.len);

    for (listed.values, out) |value, *place| {
        place.* = .{
            .code = if (value.main) "" else value.code,
            .locale = value.code,
            .address = if (value.main) "" else value.address,
        };
    }

    std.debug.assert(out.len == listed.values.len);

    return .{
        .places = out,
        .detected = listed.detect_language,
    };
}

/// Every language's place, for what asks nothing else of them.
pub fn places(project: *const Project, arena: std.mem.Allocator) ![]const Place {
    return (try read(project, arena)).places;
}
