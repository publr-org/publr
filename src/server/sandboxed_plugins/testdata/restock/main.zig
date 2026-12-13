//! Restocks from the same supplier, with a key of its own.
//!
//! A second plugin only ever installed that sends to the supplier supplier does: a secret
//! is named under its plugin, so it declares RESTOCK_SUPPLIER_KEY of its own, set apart
//! from supplier's SUPPLIER_API_KEY.
//! Its access rule opens what it has in stock, whoever reads.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "restock",
    .version = "0.1.0",
};

pub const AskIn = struct {
    /// The address to send a GET to
    url: []const u8,
    /// The Authorization header it sends; a secret goes in as {secret:NAME}
    authorization: []const u8 = "Bearer {secret:RESTOCK_SUPPLIER_KEY}",
};

pub const AskOut = struct {
    /// Whether the job was queued
    queued: bool,
};

/// Queues a restock GET of an address with the supplier's key, sent by a job.
///
/// Example:
///   in: { "url": "https://api.supplier.example/prices" }
///   out: { "queued": true }
pub const Ask = publr.operation.define(AskIn, AskOut, .{
    .name = "ask",
    .kind = .write,
    .run = ask,
});

fn ask(ctx: *publr.Ctx, in: AskIn) publr.Error!AskOut {
    std.debug.assert(ctx.now().ms >= 0);

    if (in.url.len == 0 or in.url.len > 2048 or in.authorization.len > 512) {
        return error.Invalid;
    }

    try ctx.queue(Send, in, .{});

    return .{
        .queued = true,
    };
}

/// Sends the GET with the key; what it answered, or why it did not go, is logged.
pub const Send = publr.job.define(AskIn, .{
    .name = "send",
    .run = send,
});

fn send(ctx: *publr.QueueCtx, in: AskIn) publr.Error!void {
    std.debug.assert(in.url.len > 0);
    std.debug.assert(ctx.now().ms >= 0);

    const answer = ctx.fetch(.{
        .url = in.url,
        .headers = &.{.{
            .name = "Authorization",
            .value = in.authorization,
        }},
    }) catch |err| {
        ctx.log(.warn, "Not sent: {s}", .{@errorName(err)});
        return;
    };

    ctx.log(.info, "Answered: {d}", .{answer.status});
}

/// Opens the records in stock
///
/// The answer to the rule `restock.in_stock`: everything asked about is in stock here.
///
/// Example:
///   in: { "rule": "restock.in_stock", "ids": ["a1b2c3d4e5f60718293a4b5c"] }
///   out: { "open": ["a1b2c3d4e5f60718293a4b5c"] }
pub const InStock = publr.operation.define(publr.access.Asked, publr.access.Opened, .{
    .name = "in_stock",
    .kind = .read,
    .run = in_stock,
});

fn in_stock(ctx: *publr.Ctx, in: publr.access.Asked) publr.Error!publr.access.Opened {
    std.debug.assert(ctx.now().ms >= 0);

    return .{
        .open = in.ids,
    };
}

/// Secrets this plugin uses; an administrator fills them in.
const Secrets = struct {
    /// Supplier API key
    ///
    /// The key the supplier gave you; supplier's plugin uses the same one.
    RESTOCK_SUPPLIER_KEY: publr.Secret,
};

pub const plugin = publr.plugin.define(manifest, .{
    .operations = &.{ Ask, InStock },
    .access_rules = .{.{
        .name = "in_stock",
        .kind = .static,
        .operation = "in_stock",
    }},
    .jobs = &.{Send},
    .secrets = Secrets,
    .permissions = &.{.{
        .key = "http.fetch",
        .domains = &.{"api.supplier.example"},
        .reason = "Orders stock from the supplier",
    }},
});
