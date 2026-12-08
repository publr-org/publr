//! The `approve` tool: the agent's person decides, in the agent's own terminal, what the
//! agent asked plugins to be granted that only a person may grant. Publr asks them itself
//! (MCP elicitation): the tool call's answer becomes a stream carrying Publr's question to
//! the client, the client shows it to its person, and their answer comes back as the
//! client's reply to that question, never as something the agent says. Then the tool call
//! is answered on the same stream: what was decided, and what the agent does next.
//!
//! A client that takes no stream, or answers that it cannot ask, gets the approval's
//! address in the admin instead: never the agent's word alone.
//!
//! An agent working in a branch (`--env <name>`, a device that works on copies) asked there,
//! so its approval waits in the branch's own database: it names the branch (`env`), Publr
//! reads the approval there as the device, and applies the answer there as its person.
const std = @import("std");
const http = @import("../lib/http.zig");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("registry.zig");
const remote = @import("remote.zig");
const approval = @import("../operations/approval.zig");
const model = @import("../model.zig");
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
    /// The branch the approval waits in; empty for this copy.
    env: [id_max]u8 = undefined,
    env_len: u32 = 0,
    stream: http.events.Stream = undefined,

    fn approval_id(pending: *const Pending) []const u8 {
        return pending.approval[0..pending.approval_len];
    }

    fn env_name(pending: *const Pending) []const u8 {
        return pending.env[0..pending.env_len];
    }
};

/// The questions out, one per waiting tool call, held by `serve` for the project
/// (`Project.questions`). The server runs one loop: no lock.
pub const Questions = struct {
    pendings: [pending_max]Pending = @splat(.{}),
};

pub const description = "Ask your person to approve what you asked a plugin to be granted " ++
    "that only they may grant (a plugin's answer says `approval` when one waits). Publr asks " ++
    "them in this terminal; you get their decision. If you asked in a branch (`--env <name>`), " ++
    "give that name as `env`. On No, stop that step: tell them why you need it and what else " ++
    "you could do.";

/// The tool's input: the branch the approval was asked in, if any.
pub const input_schema = "{\"type\":\"object\",\"properties\":{\"env\":{\"type\":" ++
    "\"string\",\"description\":\"The branch you asked in (what you gave --env), if you " ++
    "worked in one\"}}}";

/// `tools/call approve`: the device's waiting approval asked of its person, over a stream.
pub fn ask(
    project: *const Project,
    request: *Request,
    ctx: *Context,
    rpc_id: Value,
    device: sdk.Caller.Token,
    env: []const u8,
) http.Error!bool {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(device.user_id.len > 0);

    if (env.len > id_max) {
        return false;
    }

    const got = try waiting_of(project, ctx.arena, device, env) orelse return false;
    const waiting = got.approval.id;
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

    const question = try question_of(ctx.arena, request, got, env);
    const asked = try elicitation_of(ctx.arena, waiting, question, got.choose_mode);
    const stream = ctx.extensions.events.open(ctx, request, "message", asked, .{}) orelse
        return false;

    slot.* = .{
        .used = true,
        .approval_len = @intCast(waiting.len),
        .rpc_id_len = @intCast(rpc_text.len),
        .device_len = @intCast(device.id.len),
        .env_len = @intCast(env.len),
        .stream = stream,
    };
    @memcpy(slot.approval[0..waiting.len], waiting);
    @memcpy(slot.rpc_id[0..rpc_text.len], rpc_text);
    @memcpy(slot.device[0..device.id.len], device.id);
    @memcpy(slot.env[0..env.len], env);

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
    const text = try decide(project, ctx.arena, device, .{
        .id = approval_id,
        .env = pending.env_name(),
        .mode = mode_of(message),
    }, decision);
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

/// An approval: its id, the branch it waits in (empty: this copy), and the mode its person
/// chose for the session as they answered (empty: none asked).
const Asked = struct {
    id: []const u8,
    env: []const u8,
    mode: []const u8 = "",
};

/// The approval the device's agent waits on, here or in the branch it names; null when none
/// waits (or the branch cannot be read).
fn waiting_of(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    env: []const u8,
) http.Error!?approval.Get.Out {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(env.len <= id_max);

    if (env.len == 0) {
        var reading = identity_module.context(project, arena, .{
            .token = device,
        });
        const found = store.approvals.waiting_of_device(
            reading.db,
            arena,
            device.id,
            device.session,
        ) catch null;
        const waiting = found orelse return null;

        return registry.SDK.dispatch(&reading, approval.Get, .{
            .id = waiting,
        }) catch null;
    }

    const answer = try remote.run_in(project, arena, .{
        .token = device,
    }, &.{ "--env", env, "approval", "get" });

    if (answer.code != 0) {
        return null;
    }

    return answer_of(arena, answer.out);
}

fn answer_of(arena: std.mem.Allocator, out: []const u8) ?approval.Get.Out {
    std.debug.assert(out.len <= 1 << 26);
    std.debug.assert(id_max > 0);

    const got = std.json.parseFromSliceLeaky(approval.Get.Out, arena, out, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;

    if (got.approval.id.len == 0 or got.approval.id.len > id_max) {
        return null;
    }

    return got;
}

/// Where the person decides it in the admin: the branch's own admin when it waits there.
fn path_in(arena: std.mem.Allocator, asked: Asked) http.Error![]const u8 {
    std.debug.assert(asked.id.len > 0);

    const path = try approval.path_of(arena, asked.id);

    if (asked.env.len == 0) {
        return path;
    }

    return std.fmt.allocPrint(arena, "{s} in the branch {s}'s admin", .{ path, asked.env });
}

/// The person's answer applied, as them: what the agent is told.
fn decide(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    asked: Asked,
    decision: Decision,
) http.Error![]const u8 {
    std.debug.assert(asked.id.len > 0);
    std.debug.assert(device.user_id.len > 0);

    const path = try path_in(arena, asked);

    if (decision == .dismissed or decision == .unable) {
        return std.fmt.allocPrint(arena, "Your person did not decide here; it still waits " ++
            "for them at {s}. Tell them so, and carry on with what does not need it.", .{path});
    }

    const reading = identity_module.context(project, arena, .system);
    const account = store.users.find_by_id(reading.db, arena, device.user_id) catch null;
    const got = if (asked.env.len == 0)
        decided_here(project, arena, device, asked, decision, account)
    else
        decided_in_branch(project, arena, device, asked, decision, account);
    const decided = got catch |err| {
        return std.fmt.allocPrint(arena, "Your answer could not be applied ({t}); it waits " ++
            "at {s}.", .{ err, path });
    };

    var granted: std.ArrayList(u8) = .empty;

    for (decided.items) |item| {
        const line = .{ item.plugin, item.sentence, item.state };

        granted.print(arena, "\n- {s}: {s} ({s})", line) catch return error.OutOfMemory;
    }

    if (decision == .yes) {
        return std.fmt.allocPrint(arena, "Your person approved. Now:{s}{s}\nCarry on.", .{
            granted.items,
            try mode_said(arena, asked.mode),
        });
    }

    return std.fmt.allocPrint(arena, "Your person said No: nothing was granted.{s}\nStop " ++
        "this step. Tell them why you need it, and what else you could do: a plugin that " ++
        "needs less, another way, or going on without that part.", .{granted.items});
}

/// Decided here, as the device's person with their own roles.
fn decided_here(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    asked: Asked,
    decision: Decision,
    account: ?store.users.Credentials,
) !approval.Get.Out {
    std.debug.assert(asked.id.len > 0);
    std.debug.assert(decision == .yes or decision == .no);

    const roles = if (account) |found| found.user.roles else &.{};
    var person = identity_module.context(project, arena, .{
        .user = .{
            .id = device.user_id,
            .roles = roles,
        },
    });

    if (decision == .yes) {
        return registry.SDK.dispatch(&person, approval.Approve, .{
            .id = asked.id,
            .mode = asked.mode,
        });
    }

    return registry.SDK.dispatch(&person, approval.Refuse, .{
        .id = asked.id,
    });
}

/// Decided in the branch it waits in, as the device's person there (people travel into a
/// branch with their accounts).
fn decided_in_branch(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    asked: Asked,
    decision: Decision,
    account: ?store.users.Credentials,
) !approval.Get.Out {
    std.debug.assert(asked.env.len > 0);
    std.debug.assert(decision == .yes or decision == .no);

    const found = account orelse return error.NotFound;
    const verb = if (decision == .yes) "approve" else "refuse";
    const words: []const []const u8 = if (decision == .yes and asked.mode.len > 0)
        &.{ "approval", verb, "--id", asked.id, "--mode", asked.mode }
    else
        &.{ "approval", verb, "--id", asked.id };
    const answer = try remote.run_as_person_in(project, arena, .{
        .token = device,
    }, found.user.email, asked.env, words);

    if (answer.code != 0) {
        std.log.info("approve: the branch {s} refused: {s}", .{ asked.env, answer.err });

        return error.Conflict;
    }

    return answer_of(arena, answer.out) orelse error.Invalid;
}

fn question_of(
    arena: std.mem.Allocator,
    request: *const Request,
    got: approval.Get.Out,
    env: []const u8,
) http.Error![]const u8 {
    std.debug.assert(got.approval.id.len > 0);
    std.debug.assert(got.items.len <= store.approvals.items_max);

    const host = request.header("host") orelse "this site";
    var text: std.ArrayList(u8) = .empty;

    if (env.len == 0) {
        text.print(arena, "Approve for {s}?", .{host}) catch return error.OutOfMemory;
    } else {
        text.print(arena, "Approve for {s}, in the branch {s}?", .{ host, env }) catch
            return error.OutOfMemory;
    }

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

const mode_question =
    "\n\nFor the rest of this session, what may the agent grant without asking you?" ++
    "\n  Always ask: nothing" ++
    "\n  Auto: low and medium risk; high risk is asked" ++
    "\n  Full access: all you may grant; sealed data is still asked";

/// Publr's question for its person: Approve, and the session's mode when it has none yet.
fn elicitation_of(
    arena: std.mem.Allocator,
    waiting: []const u8,
    question: []const u8,
    choose_mode: bool,
) http.Error![]const u8 {
    std.debug.assert(waiting.len > 0);
    std.debug.assert(question.len > 0);

    const approve = .{
        .type = "boolean",
        .title = "Approve",
        .description = "Grant these permissions",
        .default = true,
    };
    const id = std.fmt.allocPrint(arena, question_prefix ++ "{s}", .{waiting}) catch
        return error.OutOfMemory;
    const written = if (choose_mode) std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "elicitation/create",
        .params = .{
            .message = std.mem.concat(arena, u8, &.{ question, mode_question }) catch
                return error.OutOfMemory,
            .requestedSchema = .{
                .type = "object",
                .properties = .{
                    .approve = approve,
                    .mode = .{
                        .type = "string",
                        .title = "This session",
                        .@"enum" = .{ "always_ask", "auto", "full_access" },
                        .enumNames = .{ "Always ask", "Auto", "Full access" },
                        .default = "auto",
                    },
                },
                .required = .{ "approve", "mode" },
            },
        },
    }, .{}) else std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "elicitation/create",
        .params = .{
            .message = question,
            .requestedSchema = .{
                .type = "object",
                .properties = .{
                    .approve = approve,
                },
                .required = .{"approve"},
            },
        },
    }, .{});

    return written catch error.OutOfMemory;
}

/// What the agent is told of the mode its person chose: empty when they chose none.
fn mode_said(arena: std.mem.Allocator, mode: []const u8) http.Error![]const u8 {
    std.debug.assert(model.agent_session.Mode.auto.text().len > 0);

    const chosen = switch (model.agent_session.parse(mode)) {
        .chosen => |chosen| chosen,
        .not_chosen, .unreadable => return "",
    };

    return std.fmt.allocPrint(arena, "\nThis session is now in {s}: from here, {s}.", .{
        chosen.label(),
        switch (chosen) {
            .always_ask => "every permission you pick is asked",
            .auto => "low and medium risk permissions you pick are granted; high risk is asked",
            .full_access => "what you pick is granted, except sealed data, which is asked",
        },
    }) catch error.OutOfMemory;
}

/// The mode the person chose in their answer; empty when it asked none.
fn mode_of(message: Value) []const u8 {
    std.debug.assert(message == .object);

    const answer = message.object.get("result") orelse return "";
    const content = if (answer == .object) answer.object.get("content") else null;
    const fields = content orelse return "";
    const mode = if (fields == .object) fields.object.get("mode") else null;
    const chosen = mode orelse return "";

    if (chosen != .string) {
        return "";
    }

    return switch (model.agent_session.parse(chosen.string)) {
        .chosen => chosen.string,
        .not_chosen, .unreadable => "",
    };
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
