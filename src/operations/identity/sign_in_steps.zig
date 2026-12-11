//! A sign-in provider's steps as core runs them: each its plugin's own operation, called as
//! the system on the plugin's behalf, built-in or installed alike. The exchange alone may
//! reach another server, within its time; whatever a step logs goes to the plugin's log
//! under `sign_in:<provider>`.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const sign_in = @import("../../model/sign_in.zig");

pub const public = @import("../../publr/sign_in.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Declared = sign_in.Declared;

/// Runs `operation`, one of `provider`'s steps, with `input`, and reads its answer as `Out`:
/// asked with the struct and answered in one, whether the plugin is compiled in or installed.
pub fn call(
    ctx: *Ctx,
    provider: Declared,
    operation: []const u8,
    comptime In: type,
    input: In,
    comptime Out: type,
) Error!Out {
    std.debug.assert(operation.len > provider.plugin.len);
    std.debug.assert(std.mem.startsWith(u8, operation, provider.plugin));

    if (ctx.sign_in_stand_in) |stand_in| {
        return stood_in(ctx, stand_in, provider, operation, In, input, Out);
    }

    var system = ctx.*;

    system.caller = .system;
    system.plugin = provider.plugin;
    system.plugin_code = false;
    system.app_plugins = null;
    system.reads = null;

    const output = try registry.SDK.call_named(&system, operation, In, Out, input);

    ctx.next_operation_id = system.next_operation_id;
    ctx.failure = system.failure;

    return output;
}

/// What a test's stand-in answers in place of the plugin: it takes and answers a value.
fn stood_in(
    ctx: *Ctx,
    stand_in: *const sdk.context.SignInStandIn,
    provider: Declared,
    operation: []const u8,
    comptime In: type,
    input: In,
    comptime Out: type,
) Error!Out {
    std.debug.assert(operation.len > provider.plugin.len);

    const arena = ctx.arena;
    const given = try sdk.operation.Json.of(arena, input);
    const output = stand_in.answer(stand_in.context, arena, operation, given) catch |err| {
        return if (err == error.BadCredentials) error.BadCredentials else error.Unavailable;
    };

    return output.as(Out, arena) catch {
        std.log.warn("sign-in provider {s}: {s} answered something else", .{
            provider.name,
            operation,
        });

        return error.Unavailable;
    };
}

/// The provider's `exchange`: who `callback` stands for, within `limit_ms`, only its own
/// claims. Any failure, or no answer in time, is logged under the provider and comes back
/// as an error: the sign-in fails with "Try again".
pub fn exchange(
    ctx: *Ctx,
    provider: Declared,
    callback: public.Callback,
    limit_ms: u32,
) Error!public.Claims {
    std.debug.assert(limit_ms > 0 and limit_ms <= sign_in.exchange_ms_max);
    std.debug.assert(provider.exchange.len > 0);

    var lines: sdk.trail.Lines = .{
        .root = 0,
        .arena = ctx.arena,
    };
    var stepping = ctx.*;
    const started = std.Io.Clock.awake.now(ctx.io);

    stepping.lines = &lines;
    stepping.sign_in_deadline = started.addDuration(.fromMilliseconds(limit_ms));

    const claims = answered(&stepping, provider, callback, limit_ms);

    ctx.next_operation_id = stepping.next_operation_id;

    if (claims) |_| {} else |err| {
        const said = if (stepping.failure) |failure| failure.message else @errorName(err);

        lines.add(.{
            .plugin = provider.plugin,
            .level = .warn,
            .text = std.fmt.allocPrint(ctx.arena, "Sign-in failed: {s}", .{said}) catch
                "Sign-in failed",
        });
        std.log.warn("sign-in with {s} failed: {s}", .{ provider.name, said });
    }

    kept(ctx, provider.name, &lines);

    return claims;
}

fn answered(
    ctx: *Ctx,
    provider: Declared,
    callback: public.Callback,
    limit_ms: u32,
) Error!public.Claims {
    std.debug.assert(limit_ms > 0);
    std.debug.assert(ctx.sign_in_deadline != null);

    var asked = callback;

    asked.provider = provider.name;

    const step = provider.exchange;
    const claims = try call(ctx, provider, step, public.Callback, asked, public.Claims);
    const finished = std.Io.Clock.awake.now(ctx.io);

    // Its own work ran past the step's time: given up on all the same.
    if (ctx.sign_in_deadline.?.durationTo(finished).toMilliseconds() > 0) {
        return ctx.fail(.{
            .name = "TimedOut",
            .status = 504,
            .message = "The provider did not answer in time",
        });
    }

    if (!std.mem.eql(u8, claims.provider, provider.name) or claims.subject.len == 0) {
        return ctx.fail(.{
            .name = "BadClaims",
            .status = 502,
            .message = "The provider answered for another provider, or no one",
        });
    }

    return claims;
}

/// The step's lines on the plugin's log, as a queued run's are.
fn kept(ctx: *Ctx, name: []const u8, lines: *const sdk.trail.Lines) void {
    std.debug.assert(name.len > 0);

    if (lines.items.items.len == 0 or ctx.sign_in_stand_in != null) {
        return;
    }

    const log = registry.registry.log orelse return;
    const call_name = std.fmt.allocPrint(ctx.arena, "sign_in:{s}", .{name}) catch return;

    registry.SDK.raise_failed(ctx, log.lines(ctx, call_name, lines.kept()));
}

/// How much of the exchange's time is left, in milliseconds: zero once spent. Null outside
/// an exchange.
pub fn time_left_ms(ctx: *const Ctx) ?i64 {
    std.debug.assert(ctx.now_ms >= 0);

    const deadline = ctx.sign_in_deadline orelse return null;
    const moment = std.Io.Clock.awake.now(ctx.io);

    return @max(0, moment.durationTo(deadline).toMilliseconds());
}
