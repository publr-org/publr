//! The copies this process manages, made once as the server or the command opens the site
//! (`plugin_states.zig` keeps it beside the plugins' states): none in the browser build,
//! which has no folders, and none for a site in memory (tests).
const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("../../sdk.zig");
const extend_process = @import("../../publr/extend/process.zig");
const route = @import("../../sdk/plugin/route.zig");
const http = @import("../../lib/http.zig");
const Project = @import("../project.zig").Project;
const Host = @import("host.zig").Host;

pub const State = struct {
    host: Host = undefined,
    ready: bool = false,

    pub fn init(state: *State, given: extend_process.Process) !void {
        std.debug.assert(given.db_path.len > 0);

        state.* = .{};

        if (comptime builtin.os.tag == .wasi) {
            return;
        }

        // A database that is no file (a site in memory, for tests) has no copies beside it.
        state.host.init(given.io, given.arena, given.databases(), given.db_path) catch |err| {
            if (err == error.FileNotFound) {
                return;
            }

            return err;
        };
        state.ready = true;
    }
};

/// The copies a call reaches; null where the process manages none.
pub fn of_ctx(ctx: *const sdk.Ctx) ?*Host {
    std.debug.assert(ctx.now_ms >= 0);

    const held = ctx.plugin_states orelse return null;

    return ready_host(held);
}

/// The copies a route reaches; null where the server manages none.
pub fn of_context(context: *const route.Context) ?*Host {
    const inner: *const http.Context = @ptrCast(@alignCast(context));
    const project = Project.of(inner);

    std.debug.assert(project.db_path.len > 0);

    const held = project.plugin_states orelse return null;

    return ready_host(held);
}

/// The copies the server serving keeps; null where it keeps none.
pub fn of_serving(serve: extend_process.Serving) ?*Host {
    std.debug.assert(serve.port > 0);

    const held = serve.states orelse return null;

    return ready_host(held);
}

fn ready_host(held: *anyopaque) ?*Host {
    const state = @import("../plugin_states.zig").branches_of(held);

    if (!state.ready) {
        return null;
    }

    std.debug.assert(state.host.data_dir_len > 0);

    return &state.host;
}
