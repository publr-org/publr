//! Branches: copies of the site to build and check one thing in, then merge or delete.
//!
//! Each a folder under `data/branches/` with its own database, apps, plugins and server,
//! reached under the site's own address at `/branches/<name>/`, which this server passes to
//! the branch's (`branches/forward.zig`). Commands run in one with `--env`
//! (`branches/command.zig`); in the admin they are sessions (Build lists them), each opened
//! signed in through the live site. A clone of the site sent up from a computer
//! (`publr push`) arrives as a branch (`branches/push.zig`). A branch nobody asks for rests
//! after 15 minutes and starts again when asked for. The calls are `operations/branch.zig`;
//! which copy is live, which kinds are on offer and what each shows are the mods
//! `branch.live`, `branch.kinds` and `branch.entries`, for plugins to change. The browser
//! build manages none.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../lib/http.zig");
const extend_process = @import("../publr/extend/process.zig");
const sign_in = @import("../publr/operations/sign_in.zig");
const plugin_routes = @import("plugin_routes.zig");
const branch = @import("../operations/branch.zig");
const state = @import("branches/state.zig");
const process = @import("branches/process.zig");
const push = @import("branches/push.zig");

pub const forwards = @import("branches/forward.zig").forwards;
pub const operator_commands = @import("branches/switching.zig").operator_commands;
pub const sign_in_at = @import("branches/switching.zig").sign_in_at;
pub const before_command = @import("branches/command.zig").before_command;
pub const hooks = @import("branches/hooks.zig").hooks;
pub const vouch_path = process.vouch_path;

/// The streams a clone sends its work to: a branch (`branches/push.zig`), and what it prepared
/// for a newer Publr (`update/arriving.zig`). None in the browser build.
pub const routes_count: u32 = 0;

pub fn register(router: *http.Router) void {
    std.debug.assert(router.routes_len < router.routes.len);

    if (comptime builtin.os.tag == .wasi) {
        return;
    }

    // A stream is kept apart from the routes it counts.
    router.stream(.post, push.path, plugin_routes.public.streamed(&push.stream));

    const arriving = @import("update/arriving.zig");

    router.stream(.post, arriving.path, plugin_routes.public.streamed(&arriving.stream));
}

/// `serve` listening: this copy's own session cookie, its port noted, and where the site is
/// reached, under which its copies are.
pub fn serving(serve: extend_process.Serving) !void {
    std.debug.assert(serve.port > 0);

    const host = state.of_serving(serve) orelse return;
    const server = serve.served();
    const current = host.current_name();

    host.port = serve.port;

    // The live server's own addresses, unless the server that started this copy passed the
    // site's on.
    if (!host.addresses.known()) {
        const own = try server.addresses(serve.arena);

        host.addresses = .{
            .site = own.site,
            .admin = own.admin,
        };
    }

    // A copy something in front routes by name starts with nobody signed in: whoever opens
    // it is signed in again by the live copy (`sign_in_at`), so a copy that rested never
    // outlives a sign-out there.
    const system = try server.system(serve.arena);
    const live = try branch.live_of(@import("../sdk/plugin/context.zig").host_of(system).inner);

    if (process.copies_routed() and !std.mem.eql(u8, live, current)) {
        _ = try system.call(sign_in.EndSessions, .{
            .everyone = true,
        });
    }

    // Production keeps the site's own cookie; every other copy has one of its own, so a
    // sign-in to one copy never signs you out of another on the same host.
    if (!std.mem.eql(u8, current, "production")) {
        const cookie = try std.fmt.allocPrint(serve.arena, "publr_session_{s}", .{current});

        server.set_session_cookie(cookie);
    }
}

test {
    std.testing.refAllDecls(@import("branches/host.zig"));
    std.testing.refAllDecls(@import("branches/command.zig"));
    std.testing.refAllDecls(@import("branches/forward.zig"));
    std.testing.refAllDecls(@import("branches/starting.zig"));
    std.testing.refAllDecls(@import("branches/hooks.zig"));
    std.testing.refAllDecls(@import("branches/switching.zig"));
    std.testing.refAllDecls(@import("branches/aliases.zig"));
    std.testing.refAllDecls(@import("branches/address.zig"));
    std.testing.refAllDecls(@import("../operations/branch_alias.zig"));
    std.testing.refAllDecls(push);
    std.testing.refAllDecls(@import("branches/tests_run.zig"));
    std.testing.refAllDecls(branch);
}
