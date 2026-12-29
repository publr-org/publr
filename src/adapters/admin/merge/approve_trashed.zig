//! The records a branch added and moved to its own trash, nobody restoring them since:
//! merging leaves them out (`merge accept`), never landing them on the copy it merges into as
//! trash, and the review offers to remove them for good here in the branch.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const records = @import("../../../operations/record.zig");
const merge_admin = @import("../merge.zig");
const merge_kept = @import("../../../server/merge/kept.zig");

const admin = publr.Host.admin_pages;
const Request = publr.Host.Request;
const Response = publr.Host.Response;
const Context = publr.Host.Context;
const Error = publr.Host.HttpError;

/// Records removed for good by one press: the rest wait for the next.
pub const purge_max: u32 = 200;

/// `POST /admin/merge/<branch>/purge`, in the branch: up to `purge_max` of the records it
/// added and trashed removed for good, then the review again.
pub fn purge(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .POST);

    const post = try admin.accept(request, response, ctx, merge_admin.prefix) orelse return;
    const session = post.page;
    const branch = request.param("branch") orelse "";
    const arena = session.arena();
    const back = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}/approve", .{branch});
    const ids = ids_of(session.ctx(), arena) catch |err| return session.fail(err, back);

    for (ids) |id| {
        var step = session.ctx().scope();
        defer step.end();

        _ = session.ctx().call(records.Purge, .{
            .id = id,
        }) catch |err| return session.fail(err, back);
    }

    std.debug.assert(ids.len <= purge_max);

    try response.redirect(.see_other, back);
}

/// The records the branch added and trashed, up to `purge_max`, read here in the branch.
fn ids_of(ctx: *publr.Ctx, arena: std.mem.Allocator) publr.Error![]const []const u8 {
    std.debug.assert(purge_max > 0);

    const database = publr.Host.database(ctx);

    return merge_kept.trashed_ids(database, arena, purge_max) catch |err| {
        // Out of memory stays what it is; the database failing is the call's.
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
    };
}
