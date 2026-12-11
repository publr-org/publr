const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/identity/links.zig");
const store = @import("../../store.zig");
const sign_in = @import("../../model/sign_in.zig");
const providers = @import("providers.zig");
const steps = @import("sign_in_steps.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

/// 32 random bytes, base64url without padding.
pub const code_len: u32 = 43;
const base64 = std.base64.url_safe_no_pad;

pub const Ask = struct {
    pub const shape = public.Ask;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);
        std.debug.assert(ctx.now_ms >= 0);

        const provider = try providers.find(ctx, in.provider) orelse return error.NotFound;
        const asking = provider.ask orelse return error.NotFound;
        var buffer: [sign_in.value_len_max]u8 = undefined;
        const taken = sign_in.value_of(asking.field, in.value, &buffer) orelse {
            return error.Invalid;
        };
        const value = ctx.arena.dupe(u8, taken) catch return error.OutOfMemory;

        if (!local_next(in.next) or !valid_origin(in.origin)) {
            return error.Invalid;
        }

        if (!try providers.available(ctx, provider)) {
            return error.NotFound;
        }

        try throttle(ctx, provider.name, value);

        const made = try mint(ctx, provider, value, true);
        const link = std.fmt.allocPrint(ctx.arena, "{s}{s}&next={s}", .{
            in.origin,
            made.path,
            try query_value(ctx.arena, in.next),
        }) catch return error.OutOfMemory;

        _ = try steps.call(ctx, provider, asking.send, steps.public.Send, .{
            .provider = provider.name,
            .value = value,
            .link = link,
            .code = made.code,
        }, steps.public.Sent);

        return .{
            .sent = true,
            .value = value,
        };
    }
};

pub const SignInLink = struct {
    pub const shape = public.SignInLink;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);
        std.debug.assert(ctx.now_ms >= 0);

        const provider = try providers.find(ctx, in.provider) orelse return error.NotFound;

        if (in.value.len == 0 or in.value.len > sign_in.value_len_max) {
            return error.Invalid;
        }

        return mint(ctx, provider, in.value, false);
    }
};

pub const UseLink = struct {
    pub const shape = public.UseLink;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);
        std.debug.assert(ctx.now_ms >= 0);

        if (in.code.len != code_len) {
            return error.BadCredentials;
        }

        var hash: [store.sign_in_codes.hash_len]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(in.code, &hash, .{});

        const found = try store.sign_in_codes.find(ctx.db, ctx.arena, &hash, ctx.now_ms) orelse {
            return error.BadCredentials;
        };

        if (!std.mem.eql(u8, found.provider, in.provider)) {
            return error.BadCredentials;
        }

        if (!try store.sign_in_codes.take(ctx.db, &hash)) {
            return error.BadCredentials;
        }

        return .{
            .value = found.value,
            .asked = found.asked,
        };
    }
};

fn mint(
    ctx: *Ctx,
    provider: sign_in.Declared,
    value: []const u8,
    asked: bool,
) Error!SignInLink.Out {
    std.debug.assert(provider.name.len > 0);
    std.debug.assert(value.len > 0);

    var raw: [32]u8 = undefined;
    ctx.io.random(&raw);

    const code = ctx.arena.alloc(u8, code_len) catch return error.OutOfMemory;
    _ = base64.Encoder.encode(code, &raw);

    var hash: [store.sign_in_codes.hash_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(code, &hash, .{});

    const expires_at = ctx.now_ms + sign_in.code_lifetime_ms;

    _ = try store.sign_in_codes.cleanup(ctx.db, ctx.now_ms);
    try store.sign_in_codes.put(ctx.db, &hash, .{
        .provider = provider.name,
        .value = value,
        .asked = asked,
        .expires_at = expires_at,
    });

    return .{
        .code = code,
        .path = std.fmt.allocPrint(ctx.arena, "/auth/{s}/callback?code={s}", .{
            sign_in.path_of(provider),
            code,
        }) catch return error.OutOfMemory,
        .expires_at = expires_at,
    };
}

/// A few asks from one address, or for one value, then each waits longer (a minute, five,
/// fifteen, sixty): nobody floods an inbox or the provider. Counted whether or not an
/// account holds the value.
fn throttle(ctx: *Ctx, provider: []const u8, value: []const u8) Error!void {
    std.debug.assert(provider.len > 0);
    std.debug.assert(value.len > 0);

    const address = if (ctx.address.len > 0) ctx.address else ctx.visitor;
    const subjects = [_][]const u8{
        std.mem.concat(ctx.arena, u8, &.{ "ask\naddress\n", address }) catch {
            return error.OutOfMemory;
        },
        std.mem.concat(ctx.arena, u8, &.{ "ask\n", provider, "\n", value }) catch {
            return error.OutOfMemory;
        },
    };

    for (subjects) |subject| {
        if (ctx.auth.throttle.wait_ms(ctx.auth.throttle.key_for(subject), ctx.now_ms) > 0) {
            return error.Throttled;
        }
    }

    for (subjects) |subject| {
        _ = ctx.auth.throttle.record_failure(ctx.auth.throttle.key_for(subject), ctx.now_ms);
    }
}

fn local_next(path: []const u8) bool {
    if (path.len == 0 or path.len > 2048 or path[0] != '/') {
        return false;
    }

    if (path.len > 1 and (path[1] == '/' or path[1] == '\\')) {
        return false;
    }

    for (path) |char| {
        if (char < 0x20 or char == 0x7f) {
            return false;
        }
    }

    std.debug.assert(path[0] == '/');

    return true;
}

fn valid_origin(origin: []const u8) bool {
    const scheme_ok = std.mem.startsWith(u8, origin, "https://") or
        std.mem.startsWith(u8, origin, "http://");
    const rest = origin[(std.mem.indexOf(u8, origin, "://") orelse return false) + 3 ..];

    std.debug.assert(rest.len < origin.len);

    return scheme_ok and rest.len > 0 and origin.len <= 512 and
        std.mem.indexOfAny(u8, rest, "/?#@ ") == null;
}

fn query_value(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    std.debug.assert(text.len <= 2048);

    var out: std.ArrayList(u8) = .empty;

    for (text) |char| {
        const plain = std.ascii.isAlphanumeric(char) or char == '/' or char == '-' or
            char == '_' or char == '.';

        if (plain) {
            out.append(arena, char) catch return error.OutOfMemory;
        } else {
            out.print(arena, "%{X:0>2}", .{char}) catch return error.OutOfMemory;
        }
    }

    return out.items;
}

pub const operations = [_]type{ Ask, SignInLink, UseLink };
