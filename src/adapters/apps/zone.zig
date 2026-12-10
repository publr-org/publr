//! The zone `Publr.build.date` writes a moment in: the one the page names, or the site's,
//! which the page then depends on and is built again when it changes.

const std = @import("std");
const zone = @import("../../lib/zone.zig");
const site_zone = @import("../../sdk/site_zone.zig");
const Context = @import("context.zig").Context;

/// The rule of the zone named `named` (`Europe/Warsaw`), or of the site's when it is empty;
/// null for a name no zone has.
pub fn rule(ctx: *const Context, named: []const u8) !?[]const u8 {
    std.debug.assert(site_zone.dependency_key.len > 0);
    std.debug.assert(ctx.app.built_at >= 0);

    if (named.len > 0) {
        return zone.rule_of(named);
    }

    if (ctx.deps) |deps| {
        deps.record_key(site_zone.dependency_key);
    }

    var sdk_ctx = ctx.sdk_context();

    return try site_zone.rule(&sdk_ctx);
}
