//! `branch.alias` and `branch.unalias`, and what the other branch calls ask of the aliases:
//! which copy is live (`master`), which branch this computer's address shows (`address`,
//! set by `branch.create`, given back by `branch.delete`), and the copy another name stands
//! for. The file and its two meanings are `server/branches/aliases.zig`.
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/branch.zig");
const branch = @import("branch.zig");
const state = @import("../server/branches/state.zig");
const aliases_module = @import("../server/branches/aliases.zig");
const actions = @import("../server/branches/actions.zig");
const place = @import("../server/branches/place.zig");
const Host = @import("../server/branches/host.zig").Host;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Aliases = aliases_module.Aliases;

/// The site's aliases as they are now. One that does not read refuses: which copy is live
/// guards who may write it.
pub fn read(keeper: *const Host, arena: std.mem.Allocator) Error!Aliases {
    std.debug.assert(keeper.root_len > 0);

    return aliases_module.read(keeper.io, arena, keeper.root_dir()) catch |err| {
        return failed("read", err);
    };
}

fn write(keeper: *const Host, arena: std.mem.Allocator, aliases: Aliases) Error!void {
    std.debug.assert(keeper.root_len > 0);

    aliases_module.write(keeper.io, arena, keeper.root_dir(), aliases) catch |err| {
        return failed("write", err);
    };
}

/// The site is served on this computer only, and this process is the site, not a copy: what
/// `Project.test_clock` says, carried on every call as `test_clock`. Never on Publr Cloud
/// (hosted), nor on a server of your own at a public address.
fn on_this_computer(ctx: *const Ctx) bool {
    std.debug.assert(ctx.now_ms >= 0);

    return ctx.test_clock and !ctx.on_copy;
}

/// The copy `name` stands for: the one an alias other than `address` names, else `name`.
pub fn resolved(ctx: *Ctx, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len <= 1024);

    // Off a site with branches (the browser build) every name stands for itself.
    const keeper = state.of_ctx(ctx) orelse return name;

    if (name.len == 0 or std.mem.eql(u8, name, aliases_module.address)) {
        return name;
    }

    const aliases = try read(keeper, ctx.arena);

    return aliases.target_of(name) orelse name;
}

/// A branch just made: on this computer, the site's address shows it from now on.
pub fn show_at_address(ctx: *Ctx, made: branch.Entry) Error!void {
    std.debug.assert(made.name.len > 0);

    if (made.kind != .branch or !on_this_computer(ctx)) {
        return;
    }

    const keeper = try branch.host(ctx);
    const aliases = try read(keeper, ctx.arena);
    const moved = aliases.with(ctx.arena, aliases_module.address, made.name) catch |err| {
        return failed("address", err);
    };

    try write(keeper, ctx.arena, moved);
}

/// Before a copy is deleted: one an alias of its own names stays (point the alias elsewhere
/// first); a branch the address shows may go, and the address is given back once it has.
pub fn kept_for(ctx: *Ctx, name: []const u8) Error!bool {
    std.debug.assert(name.len > 0);

    const keeper = try branch.host(ctx);
    const aliases = try read(keeper, ctx.arena);
    const naming = try aliases.naming(ctx.arena, name);

    for (naming) |alias| {
        if (!std.mem.eql(u8, alias, aliases_module.address)) {
            return true;
        }
    }

    return false;
}

/// After a copy is deleted: the address that showed it shows the live site again.
pub fn release(ctx: *Ctx, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);

    const keeper = try branch.host(ctx);
    const aliases = try read(keeper, ctx.arena);
    const shown = aliases.target_of(aliases_module.address) orelse return;

    if (!std.mem.eql(u8, shown, name)) {
        return;
    }

    try write(keeper, ctx.arena, try aliases.without(ctx.arena, aliases_module.address));
}

pub const Alias = struct {
    pub const shape = public.Alias;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const keeper = try branch.host(ctx);
        const arena = ctx.arena;
        const located = keeper.locate(arena, in.name) catch |err| return failed("alias", err);
        const found = located orelse return error.NotFound;
        const copy_named = keeper.locate(arena, in.alias) catch |err| return failed("alias", err);
        const is_master = std.mem.eql(u8, in.alias, aliases_module.master);
        const is_address = std.mem.eql(u8, in.alias, aliases_module.address);

        if (is_address and !on_this_computer(ctx)) {
            return ctx.fail(public.not_on_this_computer);
        }

        const fits = if (is_address)
            found.kind == .branch and !found.production
        else if (is_master)
            found.production or found.kind == .environment
        else
            !found.production and found.kind == .environment and
                place.valid_name(in.alias) and copy_named == null;

        if (!fits) {
            return ctx.fail(public.not_aliasable);
        }

        const aliases = try read(keeper, arena);

        if (is_master) {
            try leaving_master(keeper, arena, aliases.master_target(), in.name);
        }

        const moved = aliases.with(arena, in.alias, in.name) catch |err| {
            return failed("alias", err);
        };

        try write(keeper, arena, moved);

        const entry = keeper.entry_of(arena, in.name, found, moved.master_target()) catch |err| {
            return failed("alias", err);
        };

        return branch.shown_one(ctx, entry);
    }

    /// The environment master leaves becomes staging.
    fn leaving_master(
        keeper: *Host,
        arena: std.mem.Allocator,
        before: []const u8,
        after: []const u8,
    ) Error!void {
        std.debug.assert(after.len > 0);

        if (std.mem.eql(u8, before, after) or std.mem.eql(u8, before, place.production)) {
            return;
        }

        const found = keeper.locate(arena, before) catch |err| return failed("alias", err);
        const previous = found orelse return;
        const entry = keeper.entry_of(arena, before, previous, before) catch |err| {
            return failed("alias", err);
        };

        _ = try actions.update(keeper, arena, before, entry.title, .staging, after);
    }
};

pub const Unalias = struct {
    pub const shape = public.Unalias;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.alias.len == 0) {
            return error.Invalid;
        }

        const keeper = try branch.host(ctx);
        const aliases = try read(keeper, ctx.arena);

        if (aliases.target_of(in.alias) == null) {
            return .{
                .removed = false,
            };
        }

        try write(keeper, ctx.arena, try aliases.without(ctx.arena, in.alias));

        return .{
            .removed = true,
        };
    }
};

/// What went wrong below the operation: out of memory as it is, anything else logged and
/// heard as `Unavailable`.
fn failed(what: []const u8, err: anyerror) Error {
    std.debug.assert(what.len > 0);

    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => blk: {
            std.log.warn("branch aliases {s}: {t}", .{ what, err });
            break :blk error.Unavailable;
        },
    };
}
