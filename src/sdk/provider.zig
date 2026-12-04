//! Sign-in providers as core keeps them (`model/sign_in.zig`), and a stand-in for tests:
//! providers of every kind, whose steps answer from what they are given.
const std = @import("std");
const model = @import("../model/sign_in.zig");
const public = @import("../publr/sign_in.zig");

pub const SignInProvider = model.Declared;
pub const providers_max = model.providers_max;
pub const exchange_ms_max = model.exchange_ms_max;
pub const find = model.find;
pub const proxy_of = model.proxy_of;

pub const testing = struct {
    const icon = "M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20z";

    /// Sent to the provider and back; the code says who: `<id>:<email>` verified,
    /// `<id>:<email>:unverified` not, `refuse` refused, `down` unreachable, `other` for
    /// another provider.
    pub const trusting: SignInProvider = .{
        .name = "trusting",
        .label = "Trusting",
        .icon = icon,
        .plugin = "trust",
        .authorize = "trust.authorize",
        .exchange = "trust.exchange",
    };

    /// Declared but never offered: its plugin says it is not set up.
    pub const missing: SignInProvider = .{
        .name = "missing",
        .label = "Missing",
        .icon = "M2 2h20v20H2z",
        .plugin = "trust",
        .available = "trust.never",
        .authorize = "trust.authorize",
        .exchange = "trust.exchange",
    };

    /// A proxy in front that trusts whatever `x-test-identity` says: `<id>:<email>`,
    /// vouched; anything without a colon names nobody.
    pub const forwarded: SignInProvider = .{
        .name = "forwarded",
        .label = "Forwarded",
        .icon = "M2 12h20",
        .plugin = "trust",
        .from_request = .{
            .header = "x-test-identity",
            .read = "trust.read",
        },
    };

    /// Asks for an email and "sends" the link: the stand-in keeps the last one.
    pub const mailing: SignInProvider = .{
        .name = "mailing",
        .label = "Email me a link",
        .icon = icon,
        .plugin = "trust",
        .ask = .{
            .field = .email,
            .label = "Your email",
            .send = "trust.send",
        },
        .exchange = "trust.linked",
    };

    /// Only a link someone made leads in: no button.
    pub const entering: SignInProvider = .{
        .name = "entering",
        .label = "Entering",
        .icon = icon,
        .plugin = "trust",
        .exchange = "trust.linked",
    };

    /// A prompt in the browser: its answer's `client_data` must be the challenge core made;
    /// its `id` is who, its `user_handle` their email.
    pub const prompting: SignInProvider = .{
        .name = "prompting",
        .label = "Passkey",
        .icon = icon,
        .plugin = "trust",
        .browser = .{
            .options = "trust.options",
        },
        .exchange = "trust.prompted",
    };

    pub const all = [_]SignInProvider{
        trusting,
        missing,
        forwarded,
        mailing,
        entering,
        prompting,
    };

    /// Every one but the proxy's: a session counts without its header.
    pub const without_proxy = [_]SignInProvider{
        trusting,
        missing,
        mailing,
        entering,
        prompting,
    };

    /// What the stand-in's steps saw: the last link sent.
    pub const Seen = struct {
        sent: ?public.Send = null,
        buffer: [1024]u8 = undefined,
        code_buffer: [64]u8 = undefined,
    };

    pub fn answer(
        context: *anyopaque,
        arena: std.mem.Allocator,
        operation: []const u8,
        input: []const u8,
    ) anyerror![]const u8 {
        std.debug.assert(operation.len > "trust.".len);
        std.debug.assert(input.len > 0);

        const seen: *Seen = @ptrCast(@alignCast(context));
        const step = operation["trust.".len..];
        const parse = std.json.parseFromSliceLeaky;
        const options: std.json.ParseOptions = .{
            .ignore_unknown_fields = true,
        };

        if (std.mem.eql(u8, step, "never")) {
            return "{\"available\":false}";
        }

        if (std.mem.eql(u8, step, "authorize")) {
            const asked = try parse(public.Authorize, arena, input, options);

            return std.json.Stringify.valueAlloc(arena, public.Location{
                .url = try std.fmt.allocPrint(
                    arena,
                    "https://provider.test/authorize?redirect_uri={s}&state={s}" ++
                        "&code_challenge={s}",
                    .{ asked.callback_url, asked.state, asked.code_challenge },
                ),
            }, .{});
        }

        if (std.mem.eql(u8, step, "exchange")) {
            return claims_json(arena, try parse(public.Callback, arena, input, options));
        }

        if (std.mem.eql(u8, step, "read")) {
            return read_json(arena, try parse(public.Header, arena, input, options));
        }

        if (std.mem.eql(u8, step, "send")) {
            const asked = try parse(public.Send, arena, input, options);
            const link = try copied(&seen.buffer, asked.link);

            seen.sent = .{
                .value = "",
                .link = link,
                .code = try copied(&seen.code_buffer, asked.code),
            };

            return "{\"sent\":true}";
        }

        if (std.mem.eql(u8, step, "linked")) {
            const asked = try parse(public.Callback, arena, input, options);

            return std.json.Stringify.valueAlloc(arena, public.Claims{
                .provider = asked.provider,
                .subject = asked.value,
                .email = asked.value,
                .verified = true,
            }, .{});
        }

        return prompt_step(arena, step, input);
    }

    fn prompt_step(arena: std.mem.Allocator, step: []const u8, input: []const u8) ![]const u8 {
        std.debug.assert(step.len > 0);

        const parse = std.json.parseFromSliceLeaky;
        const options: std.json.ParseOptions = .{
            .ignore_unknown_fields = true,
        };

        if (std.mem.eql(u8, step, "options")) {
            const asked = try parse(public.Challenge, arena, input, options);

            return std.json.Stringify.valueAlloc(arena, public.Prompt{
                .mode = if (asked.user.len > 0) "create" else "get",
                .credentials = &.{"pk1"},
            }, .{});
        }

        // The stand-in's "signature": the client data is the challenge itself; the user
        // handle is the person's email.
        if (std.mem.eql(u8, step, "prompted")) {
            const asked = try parse(public.Callback, arena, input, options);
            const passkey = asked.passkey orelse return error.BadCredentials;

            if (!std.mem.eql(u8, passkey.client_data, asked.code_verifier)) {
                return error.BadCredentials;
            }

            return std.json.Stringify.valueAlloc(arena, public.Claims{
                .provider = asked.provider,
                .subject = passkey.id,
                .email = passkey.user_handle,
                .verified = true,
            }, .{});
        }

        return error.NotFound;
    }

    fn copied(buffer: []u8, text: []const u8) ![]const u8 {
        std.debug.assert(buffer.len > 0);

        if (text.len > buffer.len) {
            return error.Invalid;
        }

        @memcpy(buffer[0..text.len], text);

        return buffer[0..text.len];
    }

    fn claims_json(arena: std.mem.Allocator, callback: public.Callback) ![]const u8 {
        std.debug.assert(callback.code.len > 0);

        if (std.mem.eql(u8, callback.code, "refuse")) {
            return error.BadCredentials;
        }

        if (std.mem.eql(u8, callback.code, "down")) {
            return error.Unavailable;
        }

        if (std.mem.eql(u8, callback.code, "other")) {
            return "{\"provider\":\"github\",\"subject\":\"1\"}";
        }

        var parts = std.mem.splitScalar(u8, callback.code, ':');
        const id = parts.next() orelse return error.BadCredentials;
        const email = parts.next();
        const unverified = parts.next() != null;

        return std.json.Stringify.valueAlloc(arena, public.Claims{
            .provider = callback.provider,
            .subject = id,
            .email = email,
            .verified = email != null and !unverified,
            .name = "Trusted Person",
        }, .{});
    }

    fn read_json(arena: std.mem.Allocator, header: public.Header) ![]const u8 {
        std.debug.assert(header.provider.len > 0);

        const colon = std.mem.indexOfScalar(u8, header.value, ':') orelse return "{}";

        if (colon == 0 or colon + 1 == header.value.len) {
            return "{}";
        }

        return std.json.Stringify.valueAlloc(arena, public.Read{
            .claims = .{
                .provider = header.provider,
                .subject = header.value[0..colon],
                .email = header.value[colon + 1 ..],
                .verified = true,
            },
        }, .{});
    }
};
