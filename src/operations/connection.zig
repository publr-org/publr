const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/connection.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const secret_operations = @import("secret.zig");
const vault = @import("vault.zig");
const http = @import("http.zig");
const job = @import("job.zig");
const changes = @import("project/changes.zig");
const registry = @import("../server/registry.zig");
const deps = @import("../lib/deps.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const connections = model.connections;
const relay = model.relay;
const secrets = model.secrets;
const kept = store.connections;

pub const namespace = public.namespace;

pub const operations = [_]type{ List, Start, Finish, Remove };

pub const Listed = public.Listed;

/// Core's job swapping a code for a token.
pub const job_name = "connect";

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(secrets.declared_max > 0);

        var listed: std.ArrayList(Listed) = .empty;

        for (try secret_operations.declarers(ctx)) |declarer| {
            if (in.plugin.len > 0 and !std.mem.eql(u8, in.plugin, declarer.plugin)) {
                continue;
            }

            for (declarer.secrets) |*declared| {
                if (declared.connection == null) {
                    continue;
                }

                const found: Found = .{
                    .plugin = try ctx.arena.dupe(u8, declarer.plugin),
                    .declared = declared,
                };

                try listed.append(ctx.arena, try listed_of(ctx, found));
            }
        }

        return .{
            .connections = listed.items,
        };
    }
};

pub const Start = struct {
    pub const shape = public.Start;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(connections.url_len_max > 0);

        if (in.state.len == 0 or in.code_challenge.len == 0 or in.return_url.len == 0) {
            return error.Invalid;
        }

        const found = try find(ctx, in.plugin, in.name) orelse return error.NotFound;
        const connection = found.declared.connection.?;
        const way = try way_now(ctx, connection) orelse return ctx.fail(not_ready);

        if (way == .relay) {
            return .{
                .url = try relay_start(ctx, connection, in),
            };
        }

        const client_id = try secret_operations.value_of(ctx, connection.client_id) orelse {
            return ctx.fail(not_ready);
        };
        const url = connections.authorize_url(ctx.arena, connection, .{
            .client_id = client_id,
            .return_url = in.return_url,
            .state = in.state,
            .code_challenge = in.code_challenge,
        }) catch return error.OutOfMemory;

        return .{
            .url = url,
        };
    }
};

/// The address at the relay: the site's return, state and challenge; never the verifier.
fn relay_start(ctx: *Ctx, connection: connections.Connection, in: Start.In) Error![]const u8 {
    std.debug.assert(connection.relay.len > 0);
    std.debug.assert(in.state.len > 0);

    const start: relay.Start = .{
        .return_url = in.return_url,
        .state = in.state,
        .code_challenge = in.code_challenge,
        .scope = std.mem.join(ctx.arena, " ", connection.scopes) catch {
            return error.OutOfMemory;
        },
    };

    if (relay.start_problem(start)) |problem| {
        std.log.warn("connection {s}: {s}", .{ connection.name, problem });

        return error.Invalid;
    }

    return relay.start_url(ctx.arena, connection.relay, start) catch error.OutOfMemory;
}

/// How the connection connects now: its own app once the client id is set, else its relay.
fn way_now(ctx: *Ctx, connection: connections.Connection) Error!?connections.Way {
    std.debug.assert(connection.name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const set = connection.client_id.len > 0 and
        try secret_operations.is_set(ctx, connection.client_id);

    return connections.way_of(connection, set);
}

pub const Finish = struct {
    pub const shape = public.Finish;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const secret = shape.secret;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(secrets.value_len_max > 0);

        if (in.code.len == 0 or in.code.len > 2048 or in.verifier.len == 0) {
            return error.Invalid;
        }

        const found = try find(ctx, in.plugin, in.name) orelse return error.NotFound;
        const connection = found.declared.connection.?;
        const way = try way_now(ctx, connection) orelse return ctx.fail(not_ready);
        _ = try secret_operations.key_of(ctx, .make) orelse return ctx.fail(no_key);

        // JSON at the edge: the pending code as it is kept, sealed.
        const pending = std.json.Stringify.valueAlloc(ctx.arena, Pending{
            .code = in.code,
            .verifier = in.verifier,
            .return_url = in.return_url,
            .relay = if (way == .relay) connection.relay else "",
        }, .{}) catch return error.OutOfMemory;
        const sealed = try vault.seal_in_system(ctx, try bound(ctx, found, "pending"), pending);

        try kept.begin(ctx.db, found.plugin, in.name, sealed, person_of(ctx), ctx.now_ms);
        try changed(ctx, found.plugin, in.name);
        try job.enqueue(ctx, job_name, Queued{
            .plugin = found.plugin,
            .name = in.name,
        });

        return listed_of(ctx, found);
    }
};

pub const Remove = struct {
    pub const shape = public.Remove;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        if (in.plugin.len == 0 or !connections.valid_name(in.name)) {
            return error.Invalid;
        }

        const removed = try kept.delete(ctx.db, in.plugin, in.name);

        if (removed) {
            try changed(ctx, in.plugin, in.name);
        }

        return .{
            .removed = removed,
        };
    }
};

const not_ready: sdk.operation.Failure = .{
    .name = "NotReady",
    .status = 409,
    .message = "The OAuth app's client id isn't set, and the plugin names no relay: " ++
        "set it under Settings › Security › Secrets first",
};

const no_key: sdk.operation.Failure = .{
    .name = "NoKey",
    .status = 503,
    .message = "There is nowhere to keep the project's key: set PUBLR_SECRET_KEY",
};

/// What waits sealed between the return and the swap.
const Pending = struct {
    code: []const u8,
    verifier: []const u8,
    return_url: []const u8,
    /// The relay the round trip went through; empty for the owner's own app.
    relay: []const u8 = "",
};

/// The job's input: which connection to swap the code of.
pub const Queued = struct {
    plugin: []const u8,
    name: []const u8,
};

/// A connection a plugin declares, by the secret it fills.
const Found = struct {
    plugin: []const u8,
    declared: *const secrets.Declared,
};

fn find(ctx: *Ctx, plugin: []const u8, name: []const u8) Error!?Found {
    std.debug.assert(ctx.now_ms >= 0);

    if (plugin.len == 0 or !connections.valid_name(name)) {
        return error.Invalid;
    }

    for (try secret_operations.declarers(ctx)) |declarer| {
        if (!std.mem.eql(u8, declarer.plugin, plugin)) {
            continue;
        }

        const declared = connections.find(declarer.secrets, name) orelse return null;

        return .{
            .plugin = try ctx.arena.dupe(u8, declarer.plugin),
            .declared = declared,
        };
    }

    return null;
}

fn listed_of(ctx: *Ctx, found: Found) Error!Listed {
    const connection = found.declared.connection.?;

    std.debug.assert(found.plugin.len > 0);
    std.debug.assert(connections.valid_name(connection.name));

    try depend(ctx, found.plugin, connection.name);

    const row = try kept.get(ctx.db, ctx.arena, found.plugin, connection.name);
    const way = try way_now(ctx, connection);
    const start = std.fmt.allocPrint(ctx.arena, "/auth/{s}/{s}", .{
        found.plugin,
        connection.name,
    }) catch return error.OutOfMemory;

    return .{
        .plugin = found.plugin,
        .name = connection.name,
        .secret = found.declared.name,
        .label = found.declared.label,
        .status = if (row) |each| each.status else "none",
        .message = if (row) |each| each.message else "",
        .start = start,
        .return_path = std.mem.concat(ctx.arena, u8, &.{ start, "/back" }) catch {
            return error.OutOfMemory;
        },
        .back = connection.back,
        .client_id = connection.client_id,
        .relay_host = if (way == .relay) relay.host_of(connection.relay) else "",
        .ready = way != null,
        .updated_at = if (row) |each| each.updated_at else 0,
    };
}

fn person_of(ctx: *const Ctx) []const u8 {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(ctx.job.len == 0);

    return switch (ctx.caller) {
        .user => |user| user.id,
        .token => |token| token.user_id,
        else => "",
    };
}

/// What a sealed value of the connection is bound to: its plugin, secret and part.
fn bound(ctx: *Ctx, found: Found, part: []const u8) Error![]const u8 {
    std.debug.assert(found.plugin.len > 0);
    std.debug.assert(part.len > 0);

    return std.fmt.allocPrint(ctx.arena, "{s}/{s}/{s}", .{
        found.plugin,
        found.declared.name,
        part,
    }) catch error.OutOfMemory;
}

fn key_of_connection(buffer: []u8, plugin: []const u8, name: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    return std.fmt.bufPrint(buffer, "connection:{s}/{s}", .{ plugin, name }) catch {
        return error.Invalid;
    };
}

/// A read of the connection follows it: a page showing it is drawn again as it changes.
fn depend(ctx: *Ctx, plugin: []const u8, name: []const u8) Error!void {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    var buffer: [changes.key_len_max]u8 = undefined;

    ctx.depends_on(try ctx.arena.dupe(u8, try key_of_connection(&buffer, plugin, name)));
}

fn changed(ctx: *Ctx, plugin: []const u8, name: []const u8) Error!void {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    var buffer: [changes.key_len_max]u8 = undefined;
    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };
    const keys = [_][]const u8{try key_of_connection(&buffer, plugin, name)};

    index.invalidate(&keys, ctx.now_ms) catch return error.Unavailable;
}

/// The job: the code swapped for a token, kept sealed; or the provider's reason kept.
pub fn swap_job(ctx: *Ctx, in: Queued) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.plugin.len > 0);

    const found = try find(ctx, in.plugin, in.name) orelse return;
    const row = try kept.get(ctx.db, ctx.arena, in.plugin, in.name) orelse return;

    if (row.pending.bytes.len == 0) {
        return;
    }

    _ = try secret_operations.key_of(ctx, .read) orelse return ctx.fail(no_key);

    const pending_bound = try bound(ctx, found, "pending");
    const opened = try vault.open_in_system(ctx, pending_bound, row.pending.bytes) orelse {
        return refuse(ctx, found, "The code was kept under another key");
    };
    const text = opened.value;
    // JSON at the edge: the pending code as it was kept, sealed.
    const pending = std.json.parseFromSliceLeaky(Pending, ctx.arena, text, .{
        .allocate = .alloc_always,
    }) catch return refuse(ctx, found, "The code no longer reads");
    const connection = found.declared.connection.?;

    if (pending.relay.len > 0) {
        if (!std.mem.eql(u8, pending.relay, connection.relay)) {
            return refuse(ctx, found, "The plugin changed its relay: connect again");
        }

        const form = relay.code_form(ctx.arena, pending.code, pending.verifier) catch {
            return refuse(ctx, found, "The code no longer reads");
        };

        return ask_token(ctx, found, .{
            .url = try token_address(ctx, connection.relay),
            .body = form,
            .relay = connection.relay,
        });
    }

    if (connection.client_id.len == 0) {
        return refuse(ctx, found, "The plugin no longer takes your own app: connect again");
    }

    const body = connections.code_body(
        ctx.arena,
        connection,
        pending.code,
        pending.verifier,
        pending.return_url,
    ) catch return error.OutOfMemory;

    try ask_token(ctx, found, .{
        .url = connection.token_url,
        .body = body,
    });
}

/// `<relay>/token`.
fn token_address(ctx: *Ctx, relay_url: []const u8) Error![]const u8 {
    std.debug.assert(relay.valid_relay(relay_url));
    std.debug.assert(relay.token_path.len > 0);

    return std.mem.concat(ctx.arena, u8, &.{ relay_url, relay.token_path }) catch {
        return error.OutOfMemory;
    };
}

/// A token request: where it goes, its form, and the relay it goes through (empty for the
/// owner's own app).
const Asked = struct {
    url: []const u8,
    body: []const u8,
    relay: []const u8 = "",
};

/// The token request sent as its plugin, the answer kept or refused.
fn ask_token(ctx: *Ctx, found: Found, asked: Asked) Error!void {
    std.debug.assert(asked.body.len > 0);
    std.debug.assert(found.plugin.len > 0);

    const fetcher = try fetcher_for(ctx, found.plugin) orelse {
        return refuse(ctx, found, "The plugin is not running");
    };
    const answer = http.fetch_as(ctx, fetcher, .{
        .method = "POST",
        .url = asked.url,
        .headers = &.{
            .{
                .name = "Content-Type",
                .value = "application/x-www-form-urlencoded",
            },
            .{
                .name = "Accept",
                .value = "application/json",
            },
        },
        .body = asked.body,
    }, http.timed.timeout_ms) catch |err| {
        const reason = if (ctx.failure) |failure| failure.message else @errorName(err);

        ctx.failure = null;

        return refuse(ctx, found, reason);
    };

    switch (connections.answer_of(ctx.arena, answer.status, answer.body)) {
        .token => |token| try keep(ctx, found, token, asked.relay),
        .refused => |reason| try refuse(ctx, found, reason),
    }
}

fn keep(ctx: *Ctx, found: Found, token: connections.Token, relay_url: []const u8) Error!void {
    std.debug.assert(token.access_token.len > 0);
    std.debug.assert(found.plugin.len > 0);

    _ = try secret_operations.key_of(ctx, .make) orelse return ctx.fail(no_key);

    const name = found.declared.connection.?.name;
    const access_bound = try bound(ctx, found, "access");
    const access = try vault.seal_in_system(ctx, access_bound, token.access_token);
    const refresh = if (token.refresh_token.len == 0) "" else try vault.seal_in_system(
        ctx,
        try bound(ctx, found, "refresh"),
        token.refresh_token,
    );

    try kept.connected(ctx.db, found.plugin, name, .{
        .access = access,
        .refresh = refresh,
        .expires_at = connections.expires_at(token, ctx.now_ms),
        .relay = relay_url,
    }, ctx.now_ms);
    try changed(ctx, found.plugin, name);
}

fn refuse(ctx: *Ctx, found: Found, reason: []const u8) Error!void {
    const name = found.declared.connection.?.name;

    std.debug.assert(reason.len > 0);
    std.debug.assert(found.plugin.len > 0);

    std.log.warn("connection {s}/{s}: {s}", .{ found.plugin, name, reason });
    try kept.failed(ctx.db, found.plugin, name, reason, ctx.now_ms);
    try changed(ctx, found.plugin, name);
}

/// The plugin a token request goes out for, by its grants now: compiled in or installed.
fn fetcher_for(ctx: *Ctx, plugin: []const u8) Error!?http.Fetcher {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    if (registry.SDK.compiled_access(plugin)) |access| {
        return .{
            .name = plugin,
            .access = access,
        };
    }

    const sandboxed = ctx.sandboxed_plugins orelse return null;
    const access = try sandboxed.access(ctx, plugin) orelse return null;
    const held = ctx.arena.create(@TypeOf(access)) catch return error.OutOfMemory;

    held.* = access;

    return .{
        .name = plugin,
        .access = held,
    };
}

/// The token a request of `plugin` naming `declared` carries: null when not connected.
pub fn token_of(
    ctx: *Ctx,
    plugin: []const u8,
    declared: *const secrets.Declared,
) Error!?[]const u8 {
    const connection = declared.connection orelse return null;

    std.debug.assert(plugin.len > 0);
    std.debug.assert(declared.name.len > 0);

    const row = try kept.get(ctx.db, ctx.arena, plugin, connection.name) orelse return null;

    if (!std.mem.eql(u8, row.status, "connected") or row.access.bytes.len == 0) {
        return null;
    }

    const found: Found = .{
        .plugin = plugin,
        .declared = declared,
    };
    const access_bound = try bound(ctx, found, "access");
    const opened = try vault.open_in_system(ctx, access_bound, row.access.bytes) orelse {
        return null;
    };

    if (opened.resealed) |sealed| {
        try kept.resealed(ctx.db, plugin, connection.name, .access, sealed);
    }

    return opened.value;
}

/// Before a request naming the connection's token goes out: a token that has run out (or
/// soon will) is refreshed with the refresh token kept beside it. Queued work only, as the
/// request is.
pub fn refresh_if_due(
    ctx: *Ctx,
    plugin: []const u8,
    declared: *const secrets.Declared,
) Error!void {
    const connection = declared.connection orelse return;

    std.debug.assert(plugin.len > 0);
    std.debug.assert(ctx.job.len > 0);

    const row = try kept.get(ctx.db, ctx.arena, plugin, connection.name) orelse return;
    const due = std.mem.eql(u8, row.status, "connected") and
        connections.needs_refresh(row.expires_at, ctx.now_ms);

    if (!due) {
        return;
    }

    const found: Found = .{
        .plugin = plugin,
        .declared = declared,
    };

    if (row.refresh.bytes.len == 0) {
        return refuse(ctx, found, "The token ran out and the provider gave no way to renew it");
    }

    _ = try secret_operations.key_of(ctx, .read) orelse return;

    const refresh_bound = try bound(ctx, found, "refresh");
    const opened = try vault.open_in_system(ctx, refresh_bound, row.refresh.bytes) orelse {
        return refuse(ctx, found, "The token was kept under another key");
    };
    const refresh_token = opened.value;

    if (opened.resealed) |sealed| {
        try kept.resealed(ctx.db, plugin, connection.name, .refresh, sealed);
    }

    try ask_token(ctx, found, try refresh_asked(ctx, found, row.relay, refresh_token) orelse {
        return refuse(ctx, found, "The plugin changed how it connects: connect again");
    });
}

/// A refresh goes the way the token came: through the same relay, or the owner's own app;
/// null when the plugin no longer connects that way.
fn refresh_asked(
    ctx: *Ctx,
    found: Found,
    relay_url: []const u8,
    refresh_token: []const u8,
) Error!?Asked {
    const connection = found.declared.connection.?;

    std.debug.assert(refresh_token.len > 0);
    std.debug.assert(found.plugin.len > 0);

    if (relay_url.len > 0) {
        if (!std.mem.eql(u8, relay_url, connection.relay)) {
            return null;
        }

        return .{
            .url = try token_address(ctx, relay_url),
            .body = relay.refresh_form(ctx.arena, refresh_token) catch return error.OutOfMemory,
            .relay = relay_url,
        };
    }

    if (connection.client_id.len == 0) {
        return null;
    }

    return .{
        .url = connection.token_url,
        .body = connections.refresh_body(ctx.arena, connection, refresh_token) catch {
            return error.OutOfMemory;
        },
    };
}
