//! Lets people in, for the tests of installed sign-in providers.
//!
//! A plugin only ever installed. "Email me a link" asks for an email and keeps the link core
//! made instead of sending it (`doorman.last` reads it back); its exchange says the person
//! is whoever the link was made for. "Doorman" sends people to a provider and, coming back,
//! tries a request to it: the person it names says how the request ended.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "doorman",
    .version = "0.1.0",
};

/// A link "sent".
pub const Sent = struct {
    /// The link
    link: []const u8,
};

pub const Sends = publr.record.define(Sent, .{
    .name = "doorman.sent",
    .internal = true,
});

const last_of = publr.query.prepare(
    \\*[_type == "doorman.sent"][0].link
, .{});

/// Keeps the link core made, as an email would carry it.
///
/// Example:
///   in: { "value": "ada@example.com", "link": "https://example.com/l?code=x", "code": "x" }
///   out: { "sent": true }
pub const Send = publr.operation.define(publr.sign_in.Send, publr.sign_in.Sent, .{
    .name = "send",
    .kind = .write,
    .run = send,
});

fn send(ctx: *publr.Ctx, in: publr.sign_in.Send) publr.Error!publr.sign_in.Sent {
    std.debug.assert(in.link.len > 0);
    std.debug.assert(in.code.len > 0);

    _ = try Sends.create(ctx, .{
        .link = in.link,
    });

    return .{
        .sent = true,
    };
}

/// Who a link stands for: whoever it was made for.
///
/// Example:
///   in: { "code": "x", "value": "ada@example.com" }
///   out: { "provider": "doorman_link", "subject": "ada@example.com", "verified": true }
pub const Linked = publr.operation.define(publr.sign_in.Callback, publr.sign_in.Claims, .{
    .name = "linked",
    .kind = .read,
    .run = linked,
});

fn linked(ctx: *publr.Ctx, in: publr.sign_in.Callback) publr.Error!publr.sign_in.Claims {
    std.debug.assert(ctx.now().ms >= 0);

    if (in.value.len == 0) {
        return error.BadCredentials;
    }

    return .{
        .provider = in.provider,
        .subject = in.value,
        .email = in.value,
        .verified = true,
    };
}

/// Where the provider signs people in.
///
/// Example:
///   in: { "callback_url": "https://example.com/cb", "state": "s", "code_challenge": "c" }
///   out: { "url": "https://idp.example/authorize?state=s" }
pub const Authorize = publr.operation.define(publr.sign_in.Authorize, publr.sign_in.Location, .{
    .name = "authorize",
    .kind = .read,
    .run = authorize,
});

fn authorize(ctx: *publr.Ctx, in: publr.sign_in.Authorize) publr.Error!publr.sign_in.Location {
    std.debug.assert(in.state.len > 0);

    return .{
        .url = try ctx.print("https://idp.example/authorize?state={s}", .{in.state}),
    };
}

/// Asks the provider about the code (a port on this machine): the person it names is how the
/// request ended.
///
/// Example:
///   in: { "code": "abc" }
///   out: { "provider": "doorman", "subject": "fetch:Unavailable" }
pub const Exchange = publr.operation.define(publr.sign_in.Callback, publr.sign_in.Claims, .{
    .name = "exchange",
    .kind = .read,
    .run = exchange,
});

fn exchange(ctx: *publr.Ctx, in: publr.sign_in.Callback) publr.Error!publr.sign_in.Claims {
    std.debug.assert(in.code.len > 0);

    const url = try ctx.print("http://localhost:{s}/token", .{in.code});
    const outcome = if (ctx.call(publr.operations.http.Fetch, .{
        .url = url,
    })) |_| "answered" else |err| @errorName(err);

    return .{
        .provider = in.provider,
        .subject = try ctx.print("fetch:{s}", .{outcome}),
    };
}

pub const LastIn = struct {};

pub const LastOut = struct {
    /// The last link kept
    link: []const u8,
};

/// The link kept last.
///
/// Example:
///   in: {}
///   out: { "link": "https://example.com/l?code=x" }
pub const Last = publr.operation.define(LastIn, LastOut, .{
    .name = "last",
    .kind = .read,
    .run = last,
});

fn last(ctx: *publr.Ctx, _: LastIn) publr.Error!LastOut {
    std.debug.assert(ctx.now().ms >= 0);

    return .{
        .link = try last_of.execute(ctx, ?[]const u8, .{}) orelse "",
    };
}

const icon = "M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20z";

pub const plugin = publr.plugin.define(manifest, .{
    .records = &.{Sends},
    .operations = &.{ Send, Linked, Authorize, Exchange, Last },
    .permissions = &.{.{
        .key = "http.fetch",
        .domains = &.{"localhost"},
        .reason = "Asks the provider who signed in",
    }},
    .sign_in_providers = &.{
        .{
            .name = "doorman_link",
            .label = "Email me a link",
            .icon = icon,
            .ask = .{
                .field = .email,
                .label = "Your email",
                .send = Send,
            },
            .exchange = Linked,
        },
        .{
            .name = "doorman",
            .label = "Doorman",
            .icon = icon,
            .authorize = Authorize,
            .exchange = Exchange,
        },
    },
});
