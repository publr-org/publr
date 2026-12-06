//! Approvals: a device (an agent) never grants a plugin a high-tier request. Switching one on
//! as a device puts it on the device's waiting approval instead (`divert`), and the person
//! approves the whole approval or refuses it, as themselves: in the admin, or in the agent's
//! own terminal, where Publr asks them directly.

const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("../server/registry.zig");
const model = @import("../model.zig");
const public = @import("../publr/operations/approval.zig");
const grants_public = @import("../publr/operations/plugin/grants.zig");
const plugin_state = @import("plugin/state.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const approvals = store.approvals;
const Choice = grants_public.Choice;
const Request = model.sandboxed_plugin.Request;

pub const namespace = public.namespace;

pub const operations = [_]type{ List, Get, Approve, Refuse, TakeBack };

pub const Summary = public.Summary;
pub const Item = public.Item;

/// Whether the choice switches on what only a person may grant: a high-tier request.
pub fn needs_person(ctx: *const Ctx, request: Request, choice: Choice) bool {
    std.debug.assert(choice.key.len > 0);
    std.debug.assert(request.key.len > 0);

    if (ctx.caller != .token or request.tier != .high) {
        return false;
    }

    const flagged = (choice.drafts orelse false) or (choice.private orelse false) or
        (choice.internal orelse false) or (choice.publish orelse false);

    return (choice.on orelse false) or flagged;
}

/// Puts the choice on the device's waiting approval instead of granting it: the path where
/// its person approves it.
pub fn divert(ctx: *Ctx, plugin: []const u8, request: Request, choice: Choice) Error![]const u8 {
    std.debug.assert(ctx.caller == .token);
    std.debug.assert(plugin.len > 0);

    const device = ctx.caller.token;
    const conversation = try store.ai_conversations.by_device(ctx.db, ctx.arena, device.id);
    const approval_id = try approvals.open_for(ctx.db, ctx.io, ctx.arena, .{
        .user_id = device.user_id,
        .device_id = device.id,
        .device_name = device.name,
        .conversation_id = conversation orelse "",
    }, ctx.now_ms);
    const input = std.json.Stringify.valueAlloc(ctx.arena, .{
        .name = plugin,
        .key = choice.key,
        .on = true,
        .drafts = choice.drafts,
        .private = choice.private,
        .internal = choice.internal,
        .publish = choice.publish,
        .domains = choice.domains,
    }, .{}) catch return error.OutOfMemory;

    _ = try approvals.add(ctx.db, approval_id, .{
        .plugin = plugin,
        .key = choice.key,
        .sentence = request.sentence,
        .input = input,
    }) orelse return ctx.fail(full);

    return path_of(ctx.arena, approval_id);
}

/// A device switching on a high-tier request: put on its person's approval instead of
/// granted. True when it was; the plugin's detail then says where it waits.
pub fn held_back(ctx: *Ctx, decoded: *const plugin_state.Decoded, choice: Choice) Error!bool {
    std.debug.assert(choice.key.len > 0);
    std.debug.assert(decoded.row.name.len > 0);

    if (ctx.caller != .token) {
        return false;
    }

    const asked = model.sandboxed_plugin.requests(&decoded.manifest, ctx.arena) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    for (asked) |request| {
        if (!std.mem.eql(u8, request.key, choice.key)) {
            continue;
        }

        if (!needs_person(ctx, request, choice)) {
            return false;
        }

        // Held already, nothing more asked: as it is.
        const flagged = choice.drafts != null or choice.private != null or
            choice.internal != null or choice.publish != null or choice.domains != null;

        if (!flagged and model.permission.contains(decoded.granted, choice.key)) {
            return false;
        }

        _ = try divert(ctx, decoded.row.name, request, choice);

        return true;
    }

    return false;
}

pub fn path_of(arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(id.len <= 64);

    return std.fmt.allocPrint(arena, "/admin/approvals/{s}", .{id}) catch error.OutOfMemory;
}

const full: sdk.operation.Failure = .{
    .name = "ApprovalFull",
    .status = 409,
    .message = "The approval waiting for your person is full: they decide it first",
};

const no_device: sdk.operation.Failure = .{
    .name = "PersonOnly",
    .status = 403,
    .message = "A person approves, never a device: ask your person to decide it",
};

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(approvals.approvals_max > 0);

        const person = ctx.caller.user_id() orelse return error.Denied;

        if (in.limit == 0 or in.limit > approvals.approvals_max) {
            return error.Invalid;
        }

        const rows = try approvals.list_by_user(
            ctx.db,
            ctx.arena,
            person,
            !in.all,
            in.offset,
            in.limit,
        );
        const out = ctx.arena.alloc(Summary, rows.len) catch return error.OutOfMemory;

        for (rows, out) |row, *summary| {
            summary.* = try summary_of(ctx, row);
        }

        return .{
            .approvals = out,
            .total = try approvals.count_by_user(ctx.db, person, !in.all),
        };
    }
};

pub const Get = struct {
    pub const shape = public.Get;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const id = if (in.id.len > 0) in.id else try waiting_of_caller(ctx);
        const row = try own(ctx, id);

        return answer_of(ctx, row);
    }
};

pub const Approve = struct {
    pub const shape = public.Approve;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        return decide(ctx, in.id, true);
    }
};

pub const Refuse = struct {
    pub const shape = public.Refuse;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        return decide(ctx, in.id, false);
    }
};

pub const TakeBack = struct {
    pub const shape = public.TakeBack;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        return take_back(ctx, in.id);
    }
};

/// Revokes, as the person, each request the approval granted; then it is taken back.
fn take_back(ctx: *Ctx, id: []const u8) Error!Get.Out {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller == .token) {
        return ctx.fail(no_device);
    }

    const row = try own(ctx, id);

    if (!std.mem.eql(u8, row.state, "approved")) {
        return error.Conflict;
    }

    for (try approvals.items(ctx.db, ctx.arena, row.id)) |item| {
        if (!std.mem.eql(u8, item.state, "granted")) {
            continue;
        }

        const input = std.json.Stringify.valueAlloc(ctx.arena, .{
            .name = item.plugin,
            .key = item.key,
        }, .{}) catch return error.OutOfMemory;

        ctx.failure = null;

        _ = registry.SDK.call_json(ctx, "plugin.revoke", input) catch |err| {
            const why = if (ctx.failure) |failure| failure.message else @errorName(err);

            try approvals.settle(ctx.db, row.id, @intCast(item.position), .failed, why);
            continue;
        };

        try approvals.settle(ctx.db, row.id, @intCast(item.position), .taken_back, "");
    }

    try approvals.take_back(ctx.db, row.id, ctx.caller.user_id().?, ctx.now_ms);

    return answer_of(ctx, (try approvals.get(ctx.db, ctx.arena, row.id)).?);
}

/// Grants every waiting request as the person, or none: then the approval is decided.
pub fn decide(ctx: *Ctx, id: []const u8, approved: bool) Error!Get.Out {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller == .token) {
        return ctx.fail(no_device);
    }

    const row = try own(ctx, id);

    if (!std.mem.eql(u8, row.state, "waiting")) {
        return error.Conflict;
    }

    for (try approvals.items(ctx.db, ctx.arena, row.id)) |item| {
        if (!std.mem.eql(u8, item.state, "waiting")) {
            continue;
        }

        const position: u32 = @intCast(item.position);

        if (!approved) {
            try approvals.settle(ctx.db, row.id, position, .refused, "");
            continue;
        }

        ctx.failure = null;

        _ = registry.SDK.call_json(ctx, "plugin.set_grant", item.input) catch |err| {
            const why = if (ctx.failure) |failure| failure.message else @errorName(err);

            try approvals.settle(ctx.db, row.id, position, .failed, why);
            continue;
        };

        try approvals.settle(ctx.db, row.id, position, .granted, "");
    }

    const person = ctx.caller.user_id().?;

    try approvals.decide(ctx.db, row.id, approved, person, ctx.now_ms);

    return answer_of(ctx, (try approvals.get(ctx.db, ctx.arena, row.id)).?);
}

fn answer_of(ctx: *Ctx, row: approvals.Approval) Error!Get.Out {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(approvals.items_max > 0);

    const rows = try approvals.items(ctx.db, ctx.arena, row.id);
    const out = ctx.arena.alloc(Item, rows.len) catch return error.OutOfMemory;

    for (rows, out) |item, *shown| {
        shown.* = .{
            .position = @intCast(item.position),
            .plugin = item.plugin,
            .key = item.key,
            .sentence = item.sentence,
            .state = item.state,
            .message = item.message,
        };
    }

    return .{
        .approval = try summary_of(ctx, row),
        .items = out,
        .path = try path_of(ctx.arena, row.id),
    };
}

fn summary_of(ctx: *Ctx, row: approvals.Approval) Error!Summary {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(row.state.len > 0);

    const rows = try approvals.items(ctx.db, ctx.arena, row.id);

    return .{
        .id = row.id,
        .state = row.state,
        .device = row.device_name,
        .conversation_id = row.conversation_id,
        .items = @intCast(rows.len),
        .created_at = row.created_at,
        .decided_by = row.decided_by,
        .decided_at = row.decided_at,
    };
}

/// The approval waiting that the calling device asked for: what `approval.get` reads without
/// an id.
fn waiting_of_caller(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(approvals.approvals_max > 0);

    if (ctx.caller != .token) {
        return error.Invalid;
    }

    return try approvals.waiting_of_device(ctx.db, ctx.arena, ctx.caller.token.id) orelse
        error.NotFound;
}

fn own(ctx: *Ctx, id: []const u8) Error!approvals.Approval {
    std.debug.assert(approvals.approvals_max > 0);

    if (id.len == 0 or id.len > 64) {
        return error.Invalid;
    }

    const person = ctx.caller.user_id() orelse return error.Denied;
    const row = try approvals.get(ctx.db, ctx.arena, id) orelse return error.NotFound;

    if (!std.mem.eql(u8, row.user_id, person)) {
        return error.NotFound;
    }

    return row;
}
