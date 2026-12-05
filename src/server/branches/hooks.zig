//! Core's hooks for branches: how far a device reaches on the live site, and one sign-out
//! for every copy.
//!
//! Without `production` in its access, a device's write to the live copy is refused: it
//! works on a branch, and making one changes nothing visitors see. On a copy it may do all
//! its account may. People in the admin are never affected.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const auth_events = @import("../../sdk/auth_events.zig");
const branch = @import("../../operations/branch.zig");
const actions = @import("actions.zig");
const state = @import("state.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

pub const works_on_copies: sdk.operation.Failure = .{
    .name = "WorksOnCopies",
    .status = 403,
    .message = "This device can't change the live site. Make the change in a branch for " ++
        "your person to review: `publr branch create --name <what>`, then `--env <name>`",
};

pub const hooks = [_]type{ OnLive, SignedOut };

pub const OnLive = struct {
    pub const stage: sdk.hooks.Stage = .pre;

    pub fn run(ctx: *Ctx, operation_name: []const u8, kind: sdk.operation.Kind) Error!void {
        std.debug.assert(operation_name.len > 0);

        const scope = ctx.caller.scope() orelse return;

        if (kind != .write or ctx.within.len > 0) {
            return;
        }

        const keeper = state.of_ctx(ctx) orelse return;
        const live = std.mem.eql(u8, try branch.live_of(ctx), keeper.current_name());

        if (!live) {
            ctx.on_copy = true;
        }

        if (live and scope == .write and !reaches_a_copy(operation_name)) {
            return ctx.fail(works_on_copies);
        }
    }
};

/// Making a copy, or starting one that rests (`--env` does), changes nothing visitors see.
fn reaches_a_copy(operation_name: []const u8) bool {
    std.debug.assert(operation_name.len > 0);

    return std.mem.eql(u8, operation_name, branch.Create.name) or
        std.mem.eql(u8, operation_name, branch.Open.name);
}

/// Signs people out of every copy when they sign out of the live one.
pub const SignedOut = struct {
    pub const stage: sdk.hooks.Stage = .on;
    pub const event = auth_events.SignedOut.full_name;
    pub const Payload = auth_events.SignedOut.Payload;

    pub fn run(ctx: *Ctx, left: Payload) Error!void {
        std.debug.assert(left.user.len > 0);

        everywhere(ctx, left.user) catch |err| {
            std.log.warn("branches: sign-out not passed on to the copies: {t}", .{err});
        };
    }
};

fn everywhere(ctx: *Ctx, user_id: []const u8) !void {
    std.debug.assert(user_id.len > 0);

    const keeper = state.of_ctx(ctx) orelse return;
    const live = try branch.live_of(ctx);

    if (!std.mem.eql(u8, live, keeper.current_name())) {
        return;
    }

    const found = try store.users.find_by_id(ctx.db, ctx.arena, user_id) orelse return;

    try actions.sign_out_others(keeper, ctx.arena, found.user.email);
}

test "a device without production may make a copy and start it, and nothing else" {
    try std.testing.expect(reaches_a_copy("branch.create"));
    try std.testing.expect(reaches_a_copy("branch.open"));
    try std.testing.expect(!reaches_a_copy("branch.delete"));
    try std.testing.expect(!reaches_a_copy("record.create"));
}
