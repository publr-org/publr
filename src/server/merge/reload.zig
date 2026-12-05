//! What a write left outside the database, taken in once it commits: the apps read again
//! from their folder and the installed plugins loaded again, when `merge.write` changed
//! them. Heard by a hook naming no event, at the end of the outermost operation, in the
//! process that wrote them.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const publr = @import("../../publr/root.zig");
const state_module = @import("state.zig");
const HostApi = @import("../../sdk/plugin/context.zig").HostApi;
const extend_process = @import("../../publr/extend/process.zig");

const Event = sdk.hooks.Event;

pub const Ended = struct {
    pub const stage: sdk.hooks.Stage = .on;

    pub fn run(ctx: *sdk.Ctx, event: Event) void {
        std.debug.assert(ctx.now_ms >= 0);

        var api: HostApi = .{
            .inner = ctx,
        };
        const state = state_module.of(api.ctx()) orelse return;

        if (ctx.db.transaction_depth > 0) {
            return;
        }

        state.close_reader();

        switch (event) {
            .completed => reload(state, api.ctx()),
            .failed, .emitted => {},
        }
    }
};

/// `serve` listening: the server kept, for the apps to be read again after a write.
pub fn serving(serve: extend_process.Serving) void {
    std.debug.assert(serve.port > 0);

    const held = serve.states orelse return;
    const state = @import("../plugin_states.zig").merge_of(held);

    if (state.ready) {
        state.server = serve.served();
    }
}

fn reload(state: *state_module.State, ctx: *publr.Ctx) void {
    std.debug.assert(!publr.Host.database(ctx).in_transaction());

    if (state.apps_dirty) {
        state.apps_dirty = false;

        if (state.server) |server| {
            server.reload_apps() catch |err| {
                std.log.warn("merge: apps not reloaded: {t}", .{err});
            };
        }
    }

    if (state.plugins_dirty) {
        state.plugins_dirty = false;

        publr.Host.reload_plugins(ctx);
    }
}
