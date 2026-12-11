//! Approvals: what a device (an agent) picks for a plugin that its session's mode leaves to its
//! person (`agent_session.zig`: high-tier requests in Auto, everything in Always ask) goes on
//! the device's waiting approval instead (`divert`), and the person approves the whole
//! approval or refuses it, as themselves: in the admin, or in the agent's own terminal, where
//! Publr asks them directly.

const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("../server/registry.zig");
const model = @import("../model.zig");
const public = @import("../publr/operations/approval.zig");
const grants_public = @import("../publr/operations/plugin/grants.zig");
const plugin_state = @import("plugin/state.zig");
const agent_session = @import("agent_session.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const approvals = store.approvals;
const Choice = grants_public.Choice;
const Request = model.sandboxed_plugin.Request;

pub const namespace = public.namespace;

pub const operations = [_]type{
    List,
    Get,
    Approve,
    Refuse,
    TakeBack,
    agent_session.Sessions,
    agent_session.SetMode,
};

pub const Summary = public.Summary;
pub const Item = public.Item;

/// Whether the choice switches on what the caller's session leaves to its person.
pub fn needs_person(ctx: *Ctx, request: Request, choice: Choice) Error!bool {
    std.debug.assert(choice.key.len > 0);
    std.debug.assert(request.key.len > 0);

    if (!try agent_session.asks_person(ctx, request)) {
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

    try agent_session.keep(ctx);

    const approval_id = try approvals.open_for(ctx.db, ctx.io, ctx.arena, .{
        .user_id = device.user_id,
        .device_id = device.id,
        .device_name = device.name,
        .conversation_id = conversation orelse "",
        .session_id = device.session,
    }, ctx.now_ms);
    // JSON at the edge: the `plugin.set_grant` input the approval keeps, stored.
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
        .tier = @tagName(request.tier),
    }) orelse return ctx.fail(full);

    return path_of(ctx.arena, approval_id);
}

/// A device switching on what its session leaves to its person: put on their approval instead
/// of granted. True when it was; the plugin's detail then says where it waits.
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

        if (!try needs_person(ctx, request, choice)) {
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

/// What enabling or updating granted by itself (low and medium, not `held` before) taken
/// back and put on the person's approval, when the caller's session leaves even those to its
/// person. One the agent switched off itself (`chosen`) is left off, not asked.
pub fn hold_fresh(
    ctx: *Ctx,
    decoded: *plugin_state.Decoded,
    held: []const []const u8,
    chosen: []const Choice,
) Error!void {
    std.debug.assert(decoded.row.name.len > 0);
    std.debug.assert(chosen.len <= 1 << 16);

    const asking = try agent_session.asking_of(ctx) orelse return;

    if (asking.grants_low()) {
        return;
    }

    const asked = model.sandboxed_plugin.requests(&decoded.manifest, ctx.arena) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
    var kept: std.ArrayList([]const u8) = .empty;

    for (decoded.granted) |key| {
        const request = request_of(asked, key);

        if (model.permission.contains(held, key) or request == null) {
            kept.append(ctx.arena, key) catch return error.OutOfMemory;
            continue;
        }

        if (switched_off(chosen, key)) {
            continue;
        }

        _ = try divert(ctx, decoded.row.name, request.?, .{
            .key = key,
            .on = true,
        });
    }

    decoded.granted = kept.items;
}

fn request_of(asked: []const Request, key: []const u8) ?Request {
    std.debug.assert(key.len > 0);

    for (asked) |request| {
        if (std.mem.eql(u8, request.key, key)) {
            return request;
        }
    }

    return null;
}

fn switched_off(chosen: []const Choice, key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (chosen) |choice| {
        if (std.mem.eql(u8, choice.key, key) and choice.on == false) {
            return true;
        }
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

        return decide(ctx, in.id, true, in.mode);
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

        return decide(ctx, in.id, false, "");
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

        const Revoke = grants_public.Revoke;
        const input: Revoke.In = .{
            .name = item.plugin,
            .key = item.key,
        };

        ctx.failure = null;

        _ = registry.SDK.call_named(ctx, Revoke.name, Revoke.In, Revoke.Out, input) catch |err| {
            const why = if (ctx.failure) |failure| failure.message else @errorName(err);

            try approvals.settle(ctx.db, row.id, @intCast(item.position), .failed, why);
            continue;
        };

        try approvals.settle(ctx.db, row.id, @intCast(item.position), .taken_back, "");
    }

    try approvals.take_back(ctx.db, row.id, ctx.caller.user_id().?, ctx.now_ms);

    return answer_of(ctx, (try approvals.get(ctx.db, ctx.arena, row.id)).?);
}

/// Grants every waiting request as the person, or none: then the approval is decided. With
/// `mode`, the agent session it was asked in takes that mode from now.
pub fn decide(ctx: *Ctx, id: []const u8, approved: bool, mode: []const u8) Error!Get.Out {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller == .token) {
        return ctx.fail(no_device);
    }

    const row = try own(ctx, id);

    if (!std.mem.eql(u8, row.state, "waiting")) {
        return error.Conflict;
    }

    if (mode.len > 0) {
        if (row.session_id.len == 0) {
            return error.Invalid;
        }

        _ = try agent_session.choose(ctx, row.session_id, mode);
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
            .tier = item.tier,
        };
    }

    return .{
        .approval = try summary_of(ctx, row),
        .items = out,
        .path = try path_of(ctx.arena, row.id),
        .choose_mode = try mode_open(ctx, row.session_id),
    };
}

/// Whether the session the approval was asked in (if any) has no mode yet.
fn mode_open(ctx: *Ctx, session_id: []const u8) Error!bool {
    std.debug.assert(session_id.len <= 4096);

    if (session_id.len == 0) {
        return false;
    }

    const session = try store.agent_sessions.get(ctx.db, ctx.arena, session_id) orelse
        return true;

    return session.mode.len == 0;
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
        .session_id = row.session_id,
    };
}

/// The approval waiting that the calling device asked for: what `approval.get` reads without
/// an id.
fn waiting_of_caller(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(approvals.approvals_max > 0);

    if (ctx.caller != .token) {
        return error.Invalid;
    }

    const token = ctx.caller.token;

    return try approvals.waiting_of_device(ctx.db, ctx.arena, token.id, token.session) orelse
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
