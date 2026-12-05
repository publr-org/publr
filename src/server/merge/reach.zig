//! How merging reads what no person's grants decide: this copy as Publr itself, and another
//! copy's database (a branch, its base, the copy merged into), or this one as last committed,
//! read only (`sdk/plugin/elsewhere.zig`): a write is refused there, and nothing raised there
//! is this site's. The calls merging makes are core's, so they run as the system.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const context = @import("../../sdk/plugin/context.zig");
const Db = @import("../../lib/db.zig").Db;

const Ctx = publr.Ctx;
const Error = publr.Error;
const HostApi = context.HostApi;

/// The same call, made as Publr itself: what a merge reads of this copy (its documents, its
/// activity log) whoever asked for the merge.
pub fn as_core(ctx: *Ctx) Error!*Ctx {
    const api = context.host_of(ctx);
    const made = api.inner.arena.create(HostApi) catch return error.OutOfMemory;

    std.debug.assert(api.inner.now_ms >= 0);

    made.* = .{
        .inner = api.inner,
        .reads = api.reads,
        .elsewhere = api.elsewhere,
        .person = .system,
    };

    return made.ctx();
}

/// The same call, made as Publr itself on `opened`: another copy's database, or this one
/// opened again, which sees only what is committed. Valid while `opened` is open.
pub fn on(ctx: *Ctx, opened: publr.Database) Error!*Ctx {
    const api = context.host_of(ctx);
    const connection: *Db = @ptrCast(@alignCast(opened.connection));

    std.debug.assert(api.inner.now_ms >= 0);

    if (connection == api.inner.db) {
        return error.Invalid;
    }

    const made = api.inner.arena.create(HostApi) catch return error.OutOfMemory;

    made.* = .{
        .inner = api.inner,
        .reads = api.reads,
        .person = .system,
        .elsewhere = connection,
    };

    return made.ctx();
}
