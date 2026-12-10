//! Reads the owner's calendar, once connected.
//!
//! A plugin only ever installed that declares a connection: an administrator sets the OAuth
//! app's client id and secret, presses Connect on its page, approves at the provider, and
//! its job's request then carries the token core keeps as this plugin's own. The provider
//! here is a stand-in on this machine (port 47613), as tests run it. Its second connection,
//! `relayed`, goes through a relay instead (port 47614): no client id to set.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "calendar",
    .version = "0.1.0",
};

pub const AskIn = struct {
    /// The address to send a GET to
    url: []const u8,
    /// Whether the relayed connection's token goes with it, not the calendar one's
    relayed: bool = false,
};

pub const AskOut = struct {
    /// Whether the job was queued
    queued: bool,
};

/// Queues a GET of an address with the calendar's token, sent by a job.
///
/// Example:
///   in: { "url": "https://calendar.example/events" }
///   out: { "queued": true }
pub const Ask = publr.operation.define(AskIn, AskOut, .{
    .name = "ask",
    .kind = .write,
    .run = ask,
});

fn ask(ctx: *publr.Ctx, in: AskIn) publr.Error!AskOut {
    std.debug.assert(ctx.now().ms >= 0);

    if (in.url.len == 0 or in.url.len > 2048) {
        return error.Invalid;
    }

    try ctx.queue(Send, in, .{});

    return .{
        .queued = true,
    };
}

/// Sends the GET with the token; what it answered, or why it did not go, is logged.
pub const Send = publr.job.define(AskIn, .{
    .name = "send",
    .run = send,
});

fn send(ctx: *publr.QueueCtx, in: AskIn) publr.Error!void {
    std.debug.assert(in.url.len > 0);
    std.debug.assert(ctx.now().ms >= 0);

    const own = "Bearer {secret:CALENDAR_TOKEN}";
    const relayed = "Bearer {secret:CALENDAR_RELAYED}";
    const answer = ctx.fetch(.{
        .url = in.url,
        .headers = &.{.{
            .name = "Authorization",
            .value = if (in.relayed) relayed else own,
        }},
    }) catch |err| {
        ctx.log(.warn, "Not sent: {s}", .{@errorName(err)});
        return;
    };

    ctx.log(.info, "Answered: {d}", .{answer.status});
}

const Secrets = struct {
    /// Calendar client id
    ///
    /// The OAuth app's client id, from the provider's console.
    CALENDAR_CLIENT_ID: publr.Secret,
    /// Calendar client secret
    ///
    /// The OAuth app's client secret, beside its id.
    CALENDAR_CLIENT_SECRET: publr.Secret,
    /// Calendar
    ///
    /// Connected on this plugin's page: never pasted.
    CALENDAR_TOKEN: publr.Connected(.{
        .name = "calendar",
        .authorize_url = "http://localhost:47613/authorize",
        .token_url = "http://localhost:47613/token",
        .scopes = &.{"calendar.read"},
        .client_id = "CALENDAR_CLIENT_ID",
        .client_secret = "CALENDAR_CLIENT_SECRET",
        .params = "access_type=offline",
    }),
    /// Relayed calendar
    ///
    /// Connected through its author's relay: nothing to set first.
    CALENDAR_RELAYED: publr.Connected(.{
        .name = "relayed",
        .relay = "http://localhost:47614/standin",
        .scopes = &.{"calendar.read"},
    }),
};

pub const plugin = publr.plugin.define(manifest, .{
    .operations = &.{Ask},
    .jobs = &.{Send},
    .secrets = Secrets,
    .permissions = &.{.{
        .key = "http.fetch",
        .domains = &.{ "calendar.example", "localhost" },
        .reason = "Reads the owner's calendar",
    }},
});
