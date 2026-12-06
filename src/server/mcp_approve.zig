//! The `approve` tool: the agent's person decides, in the agent's own terminal, what the
//! agent asked plugins to be granted that only a person may grant. Publr asks them itself
//! (MCP elicitation): the tool call's answer becomes a stream carrying Publr's question to
//! the client, the client shows it to its person, and their answer comes back as the
//! client's reply to that question, never as something the agent says. Then the tool call
//! is answered on the same stream: what was decided, and what the agent does next.
//!
//! A client that takes no stream, or answers that it cannot ask, gets the approval's
//! address in the admin instead: never the agent's word alone.
const std = @import("std");
const http = @import("../lib/http.zig");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("registry.zig");
const approval = @import("../operations/approval.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const Project = @import("project.zig").Project;

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;
const Value = std.json.Value;

/// Questions waiting for their person at once, at most.
const pending_max: u32 = 16;
const id_max: u32 = 64;
const rpc_id_max: u32 = 128;
const question_prefix = "approval:";

const Pending = struct {
    used: bool = false,
    approval: [id_max]u8 = undefined,
    approval_len: u32 = 0,
    /// The tool call's JSON-RPC id, as JSON: its answer goes out under it.
    rpc_id: [rpc_id_max]u8 = undefined,
    rpc_id_len: u32 = 0,
    device: [id_max]u8 = undefined,
    device_len: u32 = 0,
    stream: http.events.Stream = undefined,

    fn approval_id(pending: *const Pending) []const u8 {
        return pending.approval[0..pending.approval_len];
    }
};

/// The questions out, one per waiting tool call, held by `serve` for the project
/// (`Project.questions`). The server runs one loop: no lock.
pub const Questions = struct {
    pendings: [pending_max]Pending = @splat(.{}),
};

pub const description = "Ask your person to approve what you asked a plugin to be granted " ++
    "that only they may grant (a plugin's answer says `approval` when one waits). Publr asks " ++
    "them in this terminal; you get their decision. On No, stop that step: tell them why you " ++
    "need it and what else you could do.";

/// `tools/call approve`: the device's waiting approval asked of its person, over a stream.
pub fn ask(
    project: *const Project,
    request: *Request,
    ctx: *Context,
    rpc_id: Value,
    device: sdk.Caller.Token,
) http.Error!bool {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(device.user_id.len > 0);

    var reading = identity_module.context(project, ctx.arena, .{
        .token = device,
    });
    const found = store.approvals.waiting_of_device(reading.db, ctx.arena, device.id) catch null;
    const waiting = found orelse return false;
    const got = registry.SDK.dispatch(&reading, approval.Get, .{
        .id = waiting,
    }) catch return false;
    const accepts = request.header("accept") orelse "";

    if (std.mem.indexOf(u8, accepts, "text/event-stream") == null) {
        return false;
    }

    const questions = project.questions orelse return false;
    const slot = free_slot(questions) orelse return false;
    const rpc_text = std.json.Stringify.valueAlloc(ctx.arena, rpc_id, .{}) catch
        return error.OutOfMemory;

    if (waiting.len > id_max or rpc_text.len > rpc_id_max or device.id.len > id_max) {
        return false;
    }

    const question = try question_of(ctx.arena, request, got);
    const asked = std.json.Stringify.valueAlloc(ctx.arena, .{
        .jsonrpc = "2.0",
        .id = try std.fmt.allocPrint(ctx.arena, question_prefix ++ "{s}", .{waiting}),
        .method = "elicitation/create",
        .params = .{
            .message = question,
            .requestedSchema = .{
                .type = "object",
                .properties = .{
                    .approve = .{
                        .type = "boolean",
                        .title = "Approve",
                        .description = "Grant these permissions",
                        .default = true,
                    },
                },
                .required = .{"approve"},
            },
        },
    }, .{}) catch return error.OutOfMemory;
    const stream = ctx.extensions.events.open(ctx, request, "message", asked, .{}) orelse
        return false;

    slot.* = .{
        .used = true,
        .approval_len = @intCast(waiting.len),
        .rpc_id_len = @intCast(rpc_text.len),
        .device_len = @intCast(device.id.len),
        .stream = stream,
    };
    @memcpy(slot.approval[0..waiting.len], waiting);
    @memcpy(slot.rpc_id[0..rpc_text.len], rpc_text);
    @memcpy(slot.device[0..device.id.len], device.id);

    return true;
}

/// A client's reply to one of Publr's questions: decided as the device's person, and the
/// tool call that asked it answered. False when the message is no such reply.
pub fn answered(
    project: *const Project,
    response: *Response,
    ctx: *Context,
    message: Value,
    device: sdk.Caller.Token,
) http.Error!bool {
    std.debug.assert(message == .object);
    std.debug.assert(device.id.len > 0);

    if (message.object.get("method") != null) {
        return false;
    }

    const id = message.object.get("id") orelse return false;

    if (id != .string or !std.mem.startsWith(u8, id.string, question_prefix)) {
        return false;
    }

    const approval_id = id.string[question_prefix.len..];
    const questions = project.questions orelse return false;
    const pending = find(questions, approval_id, device.id) orelse {
        try response.text(.accepted, "");
        return true;
    };
    const decision = decision_of(message);
    const text = try decide(project, ctx.arena, device, approval_id, decision);
    const rpc_id = std.json.parseFromSliceLeaky(
        Value,
        ctx.arena,
        pending.rpc_id[0..pending.rpc_id_len],
        .{},
    ) catch Value.null;
    const answer = std.json.Stringify.valueAlloc(ctx.arena, .{
        .jsonrpc = "2.0",
        .id = rpc_id,
        .result = .{
            .content = .{.{
                .type = "text",
                .text = text,
            }},
            .isError = false,
        },
    }, .{}) catch return error.OutOfMemory;

    pending.stream.send("message", answer) catch |err| {
        // The client went away while its person decided: the decision stands either way.
        std.log.info("approve: the answer did not reach its client: {t}", .{err});
    };
    pending.stream.close();
    pending.used = false;

    try response.text(.accepted, "");

    return true;
}

const Decision = enum { yes, no, dismissed, unable };

fn decision_of(message: Value) Decision {
    std.debug.assert(message == .object);
    std.debug.assert(question_prefix.len > 0);

    const answer = message.object.get("result") orelse return .unable;

    if (answer != .object) {
        return .unable;
    }

    const action = answer.object.get("action") orelse return .unable;

    if (action != .string) {
        return .unable;
    }

    if (std.mem.eql(u8, action.string, "decline")) {
        return .no;
    }

    if (!std.mem.eql(u8, action.string, "accept")) {
        return .dismissed;
    }

    const content = answer.object.get("content") orelse return .yes;
    const approve = if (content == .object) content.object.get("approve") else null;

    if (approve != null and approve.? == .bool and !approve.?.bool) {
        return .no;
    }

    return .yes;
}

/// The person's answer applied, as them: what the agent is told.
fn decide(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    approval_id: []const u8,
    decision: Decision,
) http.Error![]const u8 {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(device.user_id.len > 0);

    const path = try approval.path_of(arena, approval_id);

    if (decision == .dismissed or decision == .unable) {
        return std.fmt.allocPrint(arena, "Your person did not decide here; it still waits " ++
            "for them at {s}. Tell them so, and carry on with what does not need it.", .{path});
    }

    const reading = identity_module.context(project, arena, .system);
    const account = store.users.find_by_id(reading.db, arena, device.user_id) catch null;
    const roles = if (account) |found| found.user.roles else &.{};
    var person = identity_module.context(project, arena, .{
        .user = .{
            .id = device.user_id,
            .roles = roles,
        },
    });
    const decided = if (decision == .yes)
        registry.SDK.dispatch(&person, approval.Approve, .{
            .id = approval_id,
        })
    else
        registry.SDK.dispatch(&person, approval.Refuse, .{
            .id = approval_id,
        });
    const got = decided catch |err| {
        return std.fmt.allocPrint(arena, "Your answer could not be applied ({t}); it waits " ++
            "at {s}.", .{ err, path });
    };

    var granted: std.ArrayList(u8) = .empty;

    for (got.items) |item| {
        const line = .{ item.plugin, item.sentence, item.state };

        granted.print(arena, "\n- {s}: {s} ({s})", line) catch return error.OutOfMemory;
    }

    if (decision == .yes) {
        return std.fmt.allocPrint(arena, "Your person approved. Now:{s}\nCarry on.", .{
            granted.items,
        });
    }

    return std.fmt.allocPrint(arena, "Your person said No: nothing was granted.{s}\nStop " ++
        "this step. Tell them why you need it, and what else you could do: a plugin that " ++
        "needs less, another way, or going on without that part.", .{granted.items});
}

fn question_of(
    arena: std.mem.Allocator,
    request: *const Request,
    got: approval.Get.Out,
) http.Error![]const u8 {
    std.debug.assert(got.approval.id.len > 0);
    std.debug.assert(got.items.len <= store.approvals.items_max);

    const host = request.header("host") orelse "this site";
    var text: std.ArrayList(u8) = .empty;

    text.print(arena, "Approve for {s}?", .{host}) catch return error.OutOfMemory;

    var last: []const u8 = "";

    for (got.items) |item| {
        if (!std.mem.eql(u8, item.state, "waiting")) {
            continue;
        }

        if (!std.mem.eql(u8, item.plugin, last)) {
            text.print(arena, "\n{s} needs:", .{item.plugin}) catch return error.OutOfMemory;
            last = item.plugin;
        }

        text.print(arena, "\n  - {s}", .{item.sentence}) catch return error.OutOfMemory;
    }

    return text.items;
}

fn free_slot(questions: *Questions) ?*Pending {
    std.debug.assert(pending_max > 0);
    std.debug.assert(questions.pendings.len == pending_max);

    for (&questions.pendings) |*pending| {
        if (!pending.used) {
            return pending;
        }

        // A stream whose client went away holds nothing: its place is free again.
        if (pending.stream.server.slots[pending.stream.index].generation !=
            pending.stream.generation)
        {
            pending.used = false;
            return pending;
        }
    }

    return null;
}

fn find(questions: *Questions, approval_id: []const u8, device_id: []const u8) ?*Pending {
    std.debug.assert(approval_id.len > 0);
    std.debug.assert(device_id.len > 0);

    for (&questions.pendings) |*pending| {
        const same = pending.used and std.mem.eql(u8, pending.approval_id(), approval_id) and
            std.mem.eql(u8, pending.device[0..pending.device_len], device_id);

        if (same) {
            return pending;
        }
    }

    return null;
}
