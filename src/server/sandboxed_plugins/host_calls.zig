//! The host functions a plugin calls beside its calls into operations: queueing a job,
//! emitting an event, logging, refusing in its own words, reading what it is granted, and
//! the two ways bytes pass for them (a copy out of the plugin's memory, an answer written
//! into room the plugin makes). Each finds its call through the instance's user data.
const std = @import("std");
const wasm = @import("publr_wasm");
const sdk = @import("../../sdk.zig");
const registry = @import("../registry.zig");
const model = @import("../../model.zig");
const wire = @import("../../sdk/plugin/wire.zig");
const job_queue = @import("../../store/job_queue.zig");
const background_work = @import("../../sdk/background_work.zig");
const invoke = @import("invoke.zig");
const shaped_call = @import("shaped_call.zig");
const shaped_read = @import("shaped_read.zig");

const Invocation = invoke.Invocation;
const invocation_of = invoke.invocation_of;
const counted = @import("counted.zig");

pub fn reply(env: *wasm.Env, output: []const u8, result_ptr: u32) u32 {
    std.debug.assert(output.len > 0);
    std.debug.assert(output.len <= std.math.maxInt(u32));

    var problem: wasm.Problem = .{};
    const offset = env.call("publr_alloc", &.{@intCast(output.len)}, &problem) catch {
        return wire.code_of(error.OutOfMemory);
    };

    // The guest's allocator answers 0 when its memory is full: writing there would overwrite
    // the bottom of its stack.
    if (offset == 0) {
        return wire.code_of(error.OutOfMemory);
    }

    const result: wire.Result = .{
        .ptr = offset,
        .len = @intCast(output.len),
    };

    if (!env.write(offset, output)) {
        return wire.code_of(error.OutOfMemory);
    }

    if (!env.write(result_ptr, std.mem.asBytes(&result))) {
        return wire.code_of(error.Invalid);
    }

    return wire.ok;
}

/// A plugin's call into Publr, at most: an outbound request with a conversation's pictures.
const call_bytes_max: u32 = 9 << 20;

pub fn copy_guest(env: *wasm.Env, ctx: *sdk.Ctx, ptr: u32, len: u32) ?[]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    if (len == 0 or len > call_bytes_max) {
        return null;
    }

    const copy = ctx.arena.alloc(u8, len) catch return null;

    return if (env.read(ptr, copy)) copy else null;
}

/// A refusal's words copied out of the plugin into the memory that lasts the whole call:
/// they travel up through calls whose working memory is given back as each ends, and are
/// few (`problems_max`), so keeping them there costs nothing worth giving back.
fn copy_said(env: *wasm.Env, ctx: *sdk.Ctx, ptr: u32, len: u32) ?[]const u8 {
    const memory = ctx.call_memory orelse ctx.arena;

    std.debug.assert(ctx.now_ms >= 0);

    if (len == 0 or len > call_bytes_max) {
        return null;
    }

    const copy = memory.alloc(u8, len) catch return null;

    return if (env.read(ptr, copy)) copy else null;
}

pub fn publr_emit(env: *wasm.Env, sent_ptr: u32) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    const ctx = invocation.ctx;
    // An event's payload is kept whole, as the plugin laid it: its hooks read it where it
    // lies, and only the queue writes it as JSON.
    const handed = shaped_read.sent_held(env, ctx.arena, sent_ptr) catch return;
    const name = handed.name;
    const payload: sdk.sandboxed_plugins.Passed = .{
        .laid = handed.piece,
    };
    const plugin = invocation.loaded.name();

    std.debug.assert(name.len > 0);
    std.debug.assert(plugin.len > 0);

    // A plugin emits its own events, `<plugin>.<event>`, and those a key it holds lets it
    // (`messaging.send`: `messaging.email`).
    const own = name.len > plugin.len + 1 and std.mem.startsWith(u8, name, plugin) and
        name[plugin.len] == '.';
    const key = model.permission.key_for_event(name);
    const let = if (key) |needed| invocation.loaded.holds(needed) else false;

    if (!own and !let) {
        log_line(invocation, .warn, "an event the plugin may not emit was not emitted");

        // A message without its key fails the write, as compiled in.
        if (key != null) {
            ctx.event_refusal = ctx.event_refusal orelse error.Denied;
        }

        return;
    }

    // An email carrying the site's media: only from a plugin that reads media, or its own
    // made files.
    const messaging = @import("../../sdk/messaging.zig");

    const reads_media = invocation.loaded.holds("media.read");

    const others_media = messaging.carries_media(ctx.arena, name, payload) and
        !messaging.carries_own_files_only(ctx, invocation.loaded.name(), payload);

    if (others_media and !reads_media) {
        log_line(invocation, .warn, "an email carrying media needs media.read");
        ctx.event_refusal = ctx.event_refusal orelse error.Denied;

        return;
    }

    // A message names the plugin that sent it.
    const sent = messaging.signed(ctx.arena, name, payload, plugin) catch |err| {
        ctx.event_refusal = ctx.event_refusal orelse err;

        return;
    };

    if (ctx.parent == null) {
        return registry.SDK.emit_alone(ctx, name, sent);
    }

    ctx.emit_passed(name, sent, null, true);
}

pub fn publr_log(env: *wasm.Env, line_ptr: u32, line_len: u32) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    var buffer: [1024]u8 = undefined;
    const line = buffer[0..@min(line_len, buffer.len)];

    if (!env.read(line_ptr, line)) {
        return;
    }

    std.debug.assert(invocation.loaded.name().len > 0);
    log_line(invocation, .info, line);
}

/// A line the plugin logged: on the call's lines, else the server's output.
fn log_line(invocation: *Invocation, level: sdk.trail.Level, line: []const u8) void {
    const name = invocation.loaded.name();

    std.debug.assert(name.len > 0);

    if (invocation.ctx.lines) |lines| {
        lines.add(.{
            .plugin = name,
            .level = level,
            .text = line,
        });

        return;
    }

    switch (level) {
        .info => std.log.info("plugin {s}: {s}", .{ name, line }),
        .warn => std.log.warn("plugin {s}: {s}", .{ name, line }),
        .err => std.log.err("plugin {s}: {s}", .{ name, line }),
    }
}

/// A queued run failed for the last time: what it wrote is undone before its `on_failure`
/// runs, whose writes are kept.
pub fn publr_undo(env: *wasm.Env) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    const ctx = invocation.ctx;
    const write = ctx.job_write orelse return;

    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(invocation.loaded.name().len > 0);

    // Before its last run only a conflict undoes, and a module made before `publr_again` was
    // there does it for one that is tried again too: nothing that follows is kept then.
    const again = write.conflict_again(ctx);

    write.undo(ctx) catch |err| {
        log_line(invocation, .warn, "the failed run's writes could not be undone");
        ctx.event_refusal = ctx.event_refusal orelse err;
    };

    if (again) {
        write.failed = false;
        ctx.db.changed_while_off = true;
    }
}

/// Whether a run ending in `Conflict` now is tried again (1), so its `on_conflict` does not
/// hear of it yet; 0 when the conflict ends it.
pub fn publr_again(env: *wasm.Env) callconv(.c) u32 {
    const invocation = invocation_of(env) orelse return 0;
    const ctx = invocation.ctx;
    const write = ctx.job_write orelse return 0;

    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(invocation.loaded.name().len > 0);

    return @intFromBool(write.conflict_again(ctx));
}

/// A line with its level: `ctx.log(.warn, ...)`.
pub fn publr_log_at(env: *wasm.Env, level: u32, line_ptr: u32, line_len: u32) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    var buffer: [1024]u8 = undefined;
    const line = buffer[0..@min(line_len, buffer.len)];

    if (!env.read(line_ptr, line)) {
        return;
    }

    std.debug.assert(invocation.loaded.name().len > 0);
    log_line(invocation, switch (level) {
        0 => .info,
        1 => .warn,
        else => .err,
    }, line);
}

/// One of the plugin's SDK collections grew past the largest it told of in the request: its
/// name and what it holds, in KiB. Kept for an out-of-memory failure and the half-limit line.
pub fn publr_held(env: *wasm.Env, name_ptr: u32, name_len: u32, kib: u32) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    var buffer: [counted.name_bytes_max]u8 = undefined;
    const name = buffer[0..@min(name_len, buffer.len)];

    if (!env.read(name_ptr, name)) {
        return;
    }

    std.debug.assert(invocation.loaded.name().len > 0);

    invocation.loaded.largest.note(name, kib);
}

/// A refusal with the status its operation's `Fails:` gives it (4xx, never 401 or 429).
pub fn publr_refuse(
    env: *wasm.Env,
    name_ptr: u32,
    name_len: u32,
    message_ptr: u32,
    message_len: u32,
    status: u32,
) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    const kept_status: u16 = if (status >= 400 and status <= 499 and status != 401 and
        status != 429) @intCast(status) else 409;

    std.debug.assert(invocation.loaded.name().len > 0);

    publr_fail(env, name_ptr, name_len, message_ptr, message_len);

    if (invocation.ctx.failure) |*failure| {
        failure.status = kept_status;
    }
}

/// One problem `.validate` found, kept beside the others until the call ends `Invalid`.
pub fn publr_problem(
    env: *wasm.Env,
    field_ptr: u32,
    field_len: u32,
    message_ptr: u32,
    message_len: u32,
) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    const ctx = invocation.ctx;
    const held = ctx.problems;

    std.debug.assert(invocation.loaded.name().len > 0);

    if (held.len >= sdk.operation.problems_max or field_len == 0 or message_len == 0) {
        return;
    }

    const field = copy_said(env, ctx, field_ptr, @min(field_len, 64)) orelse return;
    const message_len_kept = @min(message_len, sdk.operation.failure_message_len_max);
    const message = copy_said(env, ctx, message_ptr, message_len_kept) orelse return;
    const memory = ctx.call_memory orelse ctx.arena;
    const grown = memory.alloc(sdk.operation.Problem, held.len + 1) catch return;

    @memcpy(grown[0..held.len], held);
    grown[held.len] = .{
        .field = field,
        .message = message,
    };
    ctx.problems = grown;

    std.debug.assert(ctx.problems.len == held.len + 1);
}

/// The plugin refusing its call in its own words: kept as the call's failure, which the
/// error it returns next turns into the answer.
pub fn publr_fail(
    env: *wasm.Env,
    name_ptr: u32,
    name_len: u32,
    message_ptr: u32,
    message_len: u32,
) callconv(.c) void {
    const invocation = invocation_of(env) orelse return;
    const ctx = invocation.ctx;
    const name = copy_said(env, ctx, name_ptr, @min(name_len, 64)) orelse return;
    const message = if (message_len == 0)
        ""
    else
        copy_said(env, ctx, message_ptr, @min(message_len, 1024)) orelse return;

    std.debug.assert(invocation.loaded.name().len > 0);

    if (name.len > 0) {
        ctx.failure = .{
            .name = name,
            .status = 409,
            .message = message,
        };
    }
}
