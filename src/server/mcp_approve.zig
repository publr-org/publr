//! The `approve` tool: when plugins an agent installed ask for what it may not grant itself,
//! the agent calls it once it has done what it set out to install. Its person decides on one
//! page in their browser (`/admin/approvals/<id>`): `publr mcp` opens it there, and any other
//! client is told where it is. The tool call waits, its answer a stream, until the person
//! decided; the server's loop looks every few seconds (`tick`), then answers it: what was
//! allowed and denied, and that the agent carries on. The agent never decides it.
//!
//! An agent working in a branch (`--env <name>`) asked there, so its approval waits in the
//! branch's own database: it names the branch (`env`), Publr reads the approval there as the
//! device, and the page opens there.
const std = @import("std");
const http = @import("../lib/http.zig");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("registry.zig");
const remote = @import("remote.zig");
const approval = @import("../operations/approval.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const Project = @import("project.zig").Project;
const copy_poll = @import("copy_poll.zig");
const copy_run = @import("copy_run.zig");

const Request = http.Request;
const Context = http.Context;
const Value = std.json.Value;

/// Tool calls waiting for their person at once, at most.
const pending_max: u32 = 16;
const id_max: u32 = 64;
const rpc_id_max: u32 = 128;
/// How often a waiting approval is read again.
const look_every_ms: i64 = 2 * std.time.ms_per_s;

const Pending = struct {
    used: bool = false,
    approval: [id_max]u8 = undefined,
    approval_len: u32 = 0,
    /// The tool call's JSON-RPC id, as JSON: its answer goes out under it.
    rpc_id: [rpc_id_max]u8 = undefined,
    rpc_id_len: u32 = 0,
    scope: @FieldType(sdk.Caller.Token, "scope") = .read,
    device_id: [id_max]u8 = undefined,
    device_id_len: u32 = 0,
    user_id: [id_max]u8 = undefined,
    user_id_len: u32 = 0,
    /// The branch the approval waits in; empty for this copy.
    env: [id_max]u8 = undefined,
    env_len: u32 = 0,
    next_look_ms: i64 = 0,
    stream: http.events.Stream = undefined,
    /// The approval being read in the branch, never waited for: looked at on the next turns.
    polled: ?copy_poll.Polled = null,

    fn approval_id(pending: *const Pending) []const u8 {
        return pending.approval[0..pending.approval_len];
    }

    fn env_name(pending: *const Pending) []const u8 {
        return pending.env[0..pending.env_len];
    }

    fn token(pending: *const Pending) sdk.Caller.Token {
        return .{
            .id = pending.device_id[0..pending.device_id_len],
            .user_id = pending.user_id[0..pending.user_id_len],
            .scope = pending.scope,
        };
    }
};

/// The calls waiting, held by `serve` for the project (`Project.questions`). The server runs
/// one loop: no lock.
pub const Questions = struct {
    pendings: [pending_max]Pending = @splat(.{}),
};

pub const description = "Ask your person to allow what plugins you installed need and you " ++
    "may not grant yourself (a plugin's answer says `approval` when some waits). Call it once " ++
    "you have installed what you set out to: it opens one page in their browser where they " ++
    "allow or deny each, and answers when they decided. If you asked in a branch (`--env " ++
    "<name>`), give that name as `env`. For what they denied, do not do that part: tell them " ++
    "why you need it and what else you could do.";

/// The tool's input: the branch the approval was asked in, if any.
pub const input_schema = "{\"type\":\"object\",\"properties\":{\"env\":{\"type\":" ++
    "\"string\",\"description\":\"The branch you asked in (what you gave --env), if you " ++
    "worked in one\"}}}";

const approval_pages = "/admin/approvals";

/// The page where the person decides the approval, whole: in the branch it waits in, if any.
pub fn page_of(
    project: *const Project,
    request: *const Request,
    arena: std.mem.Allocator,
    id: []const u8,
    env: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(env.len <= id_max);

    const host = request.header("host") orelse "localhost";
    const origin = if (project.split())
        project.admin_origin
    else
        try std.fmt.allocPrint(arena, "http://{s}", .{host});
    const branch_part = if (env.len > 0)
        try std.fmt.allocPrint(arena, "?env={s}", .{env})
    else
        "";

    return std.fmt.allocPrint(arena, "{s}{s}{s}/{s}{s}", .{
        origin,
        project.admin_path(),
        approval_pages,
        id,
        branch_part,
    });
}

/// What `ask` did: `asked` the call waits on a stream for its person; `none` nothing waits or
/// the client takes no stream; `reading` a command reads the branch's approval, and the
/// request comes back with it (`copy_run.zig`).
pub const Asked = enum { none, asked, reading };

/// `tools/call approve`: the device's waiting approval opened for its person, the call left
/// waiting on a stream.
pub fn ask(
    project: *const Project,
    request: *Request,
    ctx: *Context,
    rpc_id: Value,
    device: sdk.Caller.Token,
    env: []const u8,
) http.Error!Asked {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(device.user_id.len > 0);

    if (env.len > id_max or device.id.len > id_max or device.user_id.len > id_max) {
        return .none;
    }

    const accepts = request.header("accept") orelse "";

    if (std.mem.indexOf(u8, accepts, "text/event-stream") == null) {
        return .none;
    }

    const waiting = switch (try waiting_in(project, ctx, device, env)) {
        .found => |id| id,
        .none => return .none,
        .reading => return .reading,
    };
    const questions = project.questions orelse return .none;
    const slot = free_slot(project.io, questions) orelse return .none;
    const rpc_text = std.json.Stringify.valueAlloc(ctx.arena, rpc_id, .{}) catch
        return error.OutOfMemory;

    if (waiting.len > id_max or rpc_text.len > rpc_id_max) {
        return .none;
    }

    const opened = try opened_of(ctx.arena, try page_of(project, request, ctx.arena, waiting, env));
    const stream = ctx.extensions.events.open(ctx, request, "message", opened, .{}) orelse
        return .none;

    slot.* = .{
        .used = true,
        .approval_len = @intCast(waiting.len),
        .rpc_id_len = @intCast(rpc_text.len),
        .scope = device.scope,
        .device_id_len = @intCast(device.id.len),
        .user_id_len = @intCast(device.user_id.len),
        .env_len = @intCast(env.len),
        .stream = stream,
    };
    @memcpy(slot.approval[0..waiting.len], waiting);
    @memcpy(slot.rpc_id[0..rpc_text.len], rpc_text);
    @memcpy(slot.device_id[0..device.id.len], device.id);
    @memcpy(slot.user_id[0..device.user_id.len], device.user_id);
    @memcpy(slot.env[0..env.len], env);

    return .asked;
}

const Waiting = union(enum) {
    found: []const u8,
    none,
    reading,
};

/// The approval the device's agent waits on, here or in the branch it names. In a branch it
/// is read by a command the server never waits for: `reading` once it is started, and the
/// request routed back here with its answer.
fn waiting_in(
    project: *const Project,
    ctx: *Context,
    device: sdk.Caller.Token,
    env: []const u8,
) http.Error!Waiting {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(env.len <= id_max);

    const arena = ctx.arena;

    if (ctx.worked()) |work| {
        if (copy_run.of(work)) |ran| {
            const got = if (ran.code == 0) try parsed(arena, ran.out()) else null;

            const found = got orelse return .none;

            return .{
                .found = found.approval.id,
            };
        }
    }

    const words = [_][]const u8{ "--env", env, "approval", "get" };
    const target = if (env.len == 0) null else try remote.target_of(project, arena, .{
        .token = device,
    }, &words);

    if (target != null and target.? == .refused) {
        return .none;
    }

    if (target != null and target.? == .copy) {
        switch (try copy_run.start(ctx, project, target.?.copy, null)) {
            .started => return .reading,
            .busy, .failed => return .none,
            .unwatched => {},
        }
    }

    const here = if (target != null and target.? == .here) "" else env;
    const found = try waiting_of(project, arena, device, here) orelse return .none;

    return .{
        .found = found,
    };
}

/// The first message on the stream: the page to open (`publr mcp` opens it in the browser),
/// and what is happening, for any other client.
fn opened_of(arena: std.mem.Allocator, page: []const u8) http.Error![]const u8 {
    std.debug.assert(page.len > 0);

    return std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .method = "notifications/message",
        .params = .{
            .level = "info",
            .logger = "publr",
            .data = .{
                .open = page,
                .text = "Waiting for your person to decide in their browser",
            },
        },
    }, .{}) catch error.OutOfMemory;
}

/// Each waiting call looked at now, not at its next turn: the person just decided here, and
/// their page closes once the agent has its answer.
pub fn answer_now(project: *const Project, scratch: std.mem.Allocator) void {
    std.debug.assert(pending_max > 0);

    const questions = project.questions orelse return;

    for (&questions.pendings) |*pending| {
        pending.next_look_ms = 0;
    }

    tick(project, scratch, 1);
}

/// Each waiting call whose approval its person decided, answered; looked at every few
/// seconds from the server's loop.
pub fn tick(project: *const Project, scratch: std.mem.Allocator, now_ms: i64) void {
    std.debug.assert(now_ms >= 0);

    const questions = project.questions orelse return;

    for (&questions.pendings) |*pending| {
        if (!pending.used or now_ms < pending.next_look_ms) {
            continue;
        }

        pending.next_look_ms = now_ms + look_every_ms;

        // A stream whose client went away waits for nobody.
        if (gone(pending)) {
            let_go(project.io, pending);
            continue;
        }

        look(project, scratch, pending) catch |err| {
            // Dropped error: looked at again on the next turn; the approval stays as it is.
            std.log.warn("approve: the approval could not be read: {t}", .{err});
        };
    }
}

fn gone(pending: *const Pending) bool {
    std.debug.assert(pending.used);

    return pending.stream.server.slots[pending.stream.index].generation !=
        pending.stream.generation;
}

/// The approval read as its device; answered and let go once it is decided.
fn look(project: *const Project, scratch: std.mem.Allocator, pending: *Pending) !void {
    std.debug.assert(pending.used);

    const id = pending.approval_id();
    const got = (if (pending.env_len > 0)
        try read_in_branch(project, scratch, pending)
    else
        try read(project, scratch, pending.token(), id, "")) orelse return;

    if (std.mem.eql(u8, got.approval.state, "waiting")) {
        return;
    }

    const rpc_text = pending.rpc_id[0..pending.rpc_id_len];
    // Dropped error: an id that no longer reads is answered under null, never left waiting.
    const rpc_id = std.json.parseFromSliceLeaky(Value, scratch, rpc_text, .{}) catch Value.null;
    const answer = try std.json.Stringify.valueAlloc(scratch, .{
        .jsonrpc = "2.0",
        .id = rpc_id,
        .result = .{
            .content = .{.{
                .type = "text",
                .text = try decided_text(scratch, got),
            }},
            .isError = false,
        },
    }, .{});

    pending.stream.send("message", answer) catch |err| {
        // The client went away while its person decided: the decision stands either way.
        std.log.info("approve: the answer did not reach its client: {t}", .{err});
    };
    pending.stream.close();
    pending.used = false;
}

/// What the agent is told: each request allowed or denied, and what it does next.
fn decided_text(arena: std.mem.Allocator, got: approval.Get.Out) ![]const u8 {
    std.debug.assert(got.approval.id.len > 0);

    var text: std.ArrayList(u8) = .empty;
    var denied = false;

    try text.appendSlice(arena, "Your person decided:");

    for (got.items) |item| {
        const allowed = std.mem.eql(u8, item.state, "granted");
        const failed = std.mem.eql(u8, item.state, "failed");
        const word = if (allowed) "allowed" else if (failed) "could not be granted" else "denied";

        denied = denied or !allowed;
        try text.print(arena, "\n- {s}: {s} ({s})", .{ item.plugin, item.sentence, word });
    }

    try text.appendSlice(arena, if (denied)
        "\nCarry on. For what was denied, do not do that part: tell them why you need it " ++
            "and what else you could do."
    else
        "\nCarry on.");

    return text.items;
}

/// The approval the device's agent waits on, here or in the branch it names; null when none
/// waits.
fn waiting_of(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    env: []const u8,
) http.Error!?[]const u8 {
    std.debug.assert(device.id.len > 0);
    std.debug.assert(env.len <= id_max);

    if (env.len == 0) {
        const reading = identity_module.context(project, arena, .{
            .token = device,
        });

        return store.approvals.waiting_of_device(reading.db, arena, device.id) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else null;
    }

    const got = read(project, arena, device, "", env) catch |err| {
        // Dropped error: the branch could not be read; the tool says nothing waits there.
        std.log.warn("approve: the branch {s} could not be read: {t}", .{ env, err });
        return null;
    };

    return if (got) |found| found.approval.id else null;
}

/// The approval `id` (empty: the device's waiting one) as the device reads it, here or in the
/// branch `env`; null when there is none.
fn read(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
    id: []const u8,
    env: []const u8,
) !?approval.Get.Out {
    std.debug.assert(id.len <= id_max);
    std.debug.assert(env.len <= id_max);

    if (env.len == 0) {
        var reading = identity_module.context(project, arena, .{
            .token = device,
        });

        return try registry.SDK.dispatch(&reading, approval.Get, .{
            .id = id,
        });
    }

    const words: []const []const u8 = if (id.len > 0)
        &.{ "--env", env, "approval", "get", "--id", id }
    else
        &.{ "--env", env, "approval", "get" };
    const answer = try remote.run_in(project, arena, .{
        .token = device,
    }, words);

    if (answer.code != 0) {
        return null;
    }

    return try std.json.parseFromSliceLeaky(approval.Get.Out, arena, answer.out, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// What `approval get` answered in a branch, read as its JSON; null when it is no approval.
fn parsed(arena: std.mem.Allocator, out: []const u8) error{OutOfMemory}!?approval.Get.Out {
    std.debug.assert(out.len <= copy_run.out_bytes_max);

    if (out.len == 0) {
        return null;
    }

    // JSON at the edge: the answer of a command run in the branch.
    const decoded = std.json.parseFromSliceLeaky(approval.Get.Out, arena, out, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });

    // Dropped error: an answer that does not read as an approval is none.
    return decoded catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// How soon a command reading a branch's approval is looked at again while it runs.
const poll_every_ms: i64 = 100;

/// The approval of a call waiting in a branch, read there by a command the loop never waits
/// for (`copy_poll.zig`): started on one look, its answer taken on a later one. Null while it
/// runs, or when it could not be read (looked at again later).
fn read_in_branch(
    project: *const Project,
    scratch: std.mem.Allocator,
    pending: *Pending,
) !?approval.Get.Out {
    std.debug.assert(pending.used);
    std.debug.assert(pending.env_len > 0);

    const now_ms = sdk.context.wall_clock_ms(project.io);

    if (pending.polled) |*polled| {
        pending.next_look_ms = now_ms + poll_every_ms;

        const ended = copy_poll.poll(polled, project.io, scratch, now_ms) orelse return null;

        pending.polled = null;
        pending.next_look_ms = now_ms + look_every_ms;

        return if (ended.code == 0) try parsed(scratch, ended.out) else null;
    }

    const words = [_][]const u8{
        "--env",
        pending.env_name(),
        "approval",
        "get",
        "--id",
        pending.approval_id(),
    };
    const device: sdk.Caller = .{
        .token = pending.token(),
    };

    switch (try remote.target_of(project, scratch, device, &words)) {
        .copy => |argv| {
            pending.polled = try copy_poll.start(project, scratch, argv, now_ms);
            pending.next_look_ms = now_ms + poll_every_ms;
            return null;
        },
        .here => return read(project, scratch, pending.token(), pending.approval_id(), ""),
        .refused => return null,
    }
}

/// The call is let go: a command still reading its branch's approval is ended.
fn let_go(io: std.Io, pending: *Pending) void {
    std.debug.assert(pending.used);

    if (pending.polled) |*polled| {
        copy_poll.stop(polled, io);
        pending.polled = null;
    }

    pending.used = false;
}

fn free_slot(io: std.Io, questions: *Questions) ?*Pending {
    std.debug.assert(pending_max > 0);
    std.debug.assert(questions.pendings.len == pending_max);

    for (&questions.pendings) |*pending| {
        if (!pending.used) {
            return pending;
        }

        if (gone(pending)) {
            let_go(io, pending);
            return pending;
        }
    }

    return null;
}
