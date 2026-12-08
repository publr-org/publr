//! Agent sessions: the mode a person chose for one agent window decides what of a plugin's
//! requests its agent grants itself and what waits for them (`approval.zig`). A session is
//! kept once it first asks its person something; until its person chooses, everything its
//! agent picks waits, and the person chooses the mode as they decide.

const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const model = @import("../model.zig");
const public = @import("../publr/operations/approval.zig");
const sealing = @import("document/sealing.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Request = model.sandboxed_plugin.Request;
const Asking = model.agent_session.Asking;
const sessions = store.agent_sessions;

pub const Session = public.Session;

/// The permissions that reach records' values, sealed ones included.
const record_keys = [_][]const u8{ "records.read", "records.write", "records.destroy" };

/// What of its picks the calling agent asks its person for; null for anyone but a device.
/// A device with no session (Publr's own AI, a client sending none) is Auto.
pub fn asking_of(ctx: *Ctx) Error!?Asking {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller != .token) {
        return null;
    }

    const token = ctx.caller.token;

    std.debug.assert(token.id.len > 0);

    if (token.session.len == 0) {
        return .high;
    }

    const row = try sessions.get(ctx.db, ctx.arena, token.session) orelse return .first;

    // Another device's session: nothing it chose holds for this one.
    if (!std.mem.eql(u8, row.device_id, token.id)) {
        return error.Denied;
    }

    return switch (model.agent_session.parse(row.mode)) {
        .not_chosen => .first,
        .chosen => |mode| Asking.of(mode),
        // A mode this release does not know is refused, never read as one it does.
        .unreadable => error.Invalid,
    };
}

/// Whether the calling agent's pick of `request` waits for its person.
pub fn asks_person(ctx: *Ctx, request: Request) Error!bool {
    std.debug.assert(request.key.len > 0);

    const asking = try asking_of(ctx) orelse return false;
    const sealed = asking == .sealed and try reaches_sealed(ctx, request);

    return asking.asks(request.tier, sealed);
}

/// Whether the request reaches data sealed with the site's key: decrypting it, or the
/// values of a type that seals any (the types it names, or every type when it names none).
pub fn reaches_sealed(ctx: *Ctx, request: Request) Error!bool {
    std.debug.assert(request.key.len > 0);

    if (std.mem.eql(u8, request.key, "encryption.decrypt")) {
        return true;
    }

    const on_records = for (record_keys) |key| {
        if (std.mem.eql(u8, request.key, key)) {
            break true;
        }
    } else false;

    if (!on_records) {
        return false;
    }

    const named = if (request.asked) |held| held.records else &.{};

    for (try store.content_types.list(ctx.db, ctx.arena)) |row| {
        if (!sealing.seals_any(row.def)) {
            continue;
        }

        if (named.len == 0) {
            return true;
        }

        for (named) |handle| {
            if (std.mem.eql(u8, handle, row.def.handle)) {
                return true;
            }
        }
    }

    return false;
}

/// The calling device's session, kept so its person sees it and chooses its mode. Nothing
/// for a call with no session.
pub fn keep(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .token);

    const token = ctx.caller.token;

    if (token.session.len == 0) {
        return;
    }

    try sessions.keep(ctx.db, .{
        .id = token.session,
        .user_id = token.user_id,
        .device_id = token.id,
        .device_name = token.name,
    }, ctx.now_ms);
}

const person_only: sdk.operation.Failure = .{
    .name = "PersonOnly",
    .status = 403,
    .message = "A person chooses a session's mode, never a device: ask your person",
};

/// The session's mode set to `mode` by the signed-in person whose session it is.
pub fn choose(ctx: *Ctx, id: []const u8, mode: []const u8) Error!Session {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller == .token) {
        return ctx.fail(person_only);
    }

    const person = ctx.caller.user_id() orelse return error.Denied;

    if (id.len == 0 or id.len > model.agent_session.id_len_max) {
        return error.Invalid;
    }

    const chosen = switch (model.agent_session.parse(mode)) {
        .chosen => |chosen| chosen,
        .not_chosen, .unreadable => return error.Invalid,
    };
    const row = try sessions.get(ctx.db, ctx.arena, id) orelse return error.NotFound;

    if (!std.mem.eql(u8, row.user_id, person)) {
        return error.NotFound;
    }

    try sessions.choose(ctx.db, id, chosen.text(), person, ctx.now_ms);

    return shown(try sessions.get(ctx.db, ctx.arena, id) orelse return error.NotFound);
}

fn shown(row: sessions.Session) Session {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(row.user_id.len > 0);

    return .{
        .id = row.id,
        .device = row.device_name,
        .device_id = row.device_id,
        .mode = row.mode,
        .started_at = row.started_at,
        .chosen_by = row.chosen_by,
        .chosen_at = row.chosen_at,
    };
}

pub const Sessions = struct {
    pub const shape = public.Sessions;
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
        std.debug.assert(sessions.sessions_max > 0);

        const person = ctx.caller.user_id() orelse return error.Denied;

        if (in.limit == 0 or in.limit > sessions.sessions_max) {
            return error.Invalid;
        }

        const rows = try sessions.list_by_user(ctx.db, ctx.arena, person, in.offset, in.limit);
        const asked = try store.approvals.asked_by_sessions(ctx.db, ctx.arena, person);
        const out = ctx.arena.alloc(Session, rows.len) catch return error.OutOfMemory;

        for (rows, out) |row, *session| {
            session.* = shown(row);

            for (asked) |found| {
                if (std.mem.eql(u8, found.session_id, row.id)) {
                    session.asked = found.plugins;
                    session.last_asked_at = found.last_at;
                }
            }
        }

        return .{
            .sessions = out,
            .total = try sessions.count_by_user(ctx.db, person),
        };
    }
};

pub const SetMode = struct {
    pub const shape = public.SetMode;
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
        std.debug.assert(ctx.db.transaction_depth >= 1);

        return choose(ctx, in.session, in.mode);
    }
};
