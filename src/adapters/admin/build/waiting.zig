//! What waits for the signed-in person in Build: the approvals and the removal lists agents
//! asked of them, as the rail's Build item counts them.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const approval = @import("../../../operations/approval.zig");
const removal = @import("../../../operations/removal.zig");

/// The count beside Build on the rail; empty for none, and for a caller who is not a person.
pub fn count(session: *const admin.Session) admin.Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (session.ctx.caller.user_id() == null) {
        return "";
    }

    var reading = session.*;
    const approvals = try waiting(&reading, approval.List);
    const removals = try waiting(&reading, removal.List);
    const total = approvals + removals;

    std.debug.assert(total >= approvals);

    if (total == 0) {
        return "";
    }

    return std.fmt.allocPrint(session.arena, "{d}", .{total});
}

/// How many of `List`'s are waiting, for whoever may call it; 0 for anyone else.
fn waiting(session: *admin.Session, comptime List: type) admin.Error!u64 {
    std.debug.assert(session.signed_in());

    if (!registry.SDK.may(&session.ctx, List)) {
        return 0;
    }

    const listed = registry.SDK.dispatch(&session.ctx, List, .{
        .limit = 1,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("admin: what waits in Build could not be counted: {t}", .{err});
            return 0;
        },
    };

    return listed.total;
}
