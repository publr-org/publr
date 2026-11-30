//! Delivery gates, as a built-in plugin declares one with `host.delivery_gate`: who may see
//! the public site. Before a page, a not-found page or an island is delivered, every gate is
//! asked about it, in plugin order. A gate may stay silent, keep what it lets through out of
//! shared caches, or answer in the page's place: a paywall, a members-only area, a site
//! still being built. The theme's assets are never gated: they show nothing of the content.
//! A gate reads the request's headers and cookies too: a share link's pass or a paywall's
//! ticket the visitor carries without being signed in.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const page_request = @import("../page_request.zig");
const caller = @import("../caller.zig");
const Error = @import("../operation.zig").Error;

pub const gates_max: u32 = 16;
pub const body_bytes_max: u32 = 64 << 10;

/// What a gate is asked about.
pub const Delivery = struct {
    /// The system's: what the gate needs to decide (its own settings, the visitor's
    /// account) it reads through operations, as the system.
    ctx: *Ctx,
    /// Who asks: nobody signed in when `visitor.signed_in()` is false.
    visitor: caller.View,
    /// The path asked for, `/` and on; an island's is its `/_islands/…` path.
    path: []const u8,
    /// Reads a request header by name, case-insensitively: `header` and `cookie` ask it.
    header_of: *const fn (source: *const anyopaque, name: []const u8) ?[]const u8 = no_header,
    source: *const anyopaque = &no_source,

    /// A header the visitor sent, by name, case aside; null when there is none.
    pub fn header(delivery: *const Delivery, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);

        return delivery.header_of(delivery.source, name);
    }

    /// A cookie the visitor sent, by name; null when there is none.
    pub fn cookie(delivery: *const Delivery, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);

        const sent = delivery.header("cookie") orelse return null;

        return page_request.cookie_in(sent, name);
    }
};

const no_source: u8 = 0;

/// A gate asked without a request, as a test asks one: no header at all.
fn no_header(_: *const anyopaque, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    return null;
}

/// What the visitor gets instead: a status from 400 to 599 and a page, HTML.
pub const Refusal = struct {
    status: u16,
    body: []const u8,

    /// Whether core takes it: a status from 400 to 599 and a page of at most 64 KiB.
    pub fn valid(refusal: Refusal) bool {
        const status_ok = refusal.status >= 400 and refusal.status <= 599;

        return status_ok and refusal.body.len <= body_bytes_max;
    }
};

pub const Verdict = union(enum) {
    /// Nothing to say: deliver as usual.
    open,
    /// Deliver, but never from or into a shared cache: the answer is for this visitor.
    private,
    /// Answer this instead.
    refuse: Refusal,
};

pub const Gate = *const fn (delivery: *const Delivery) Error!Verdict;

test "a gate reads the request's headers and cookies, none when asked without one" {
    const Headers = struct {
        fn of(_: *const anyopaque, name: []const u8) ?[]const u8 {
            std.debug.assert(name.len > 0);

            if (std.ascii.eqlIgnoreCase(name, "cookie")) {
                return "a=1; share_pass=abc";
            }

            return if (std.ascii.eqlIgnoreCase(name, "x-share-pass")) "def" else null;
        }
    };
    const source: u8 = 0;
    var host: @import("../../sdk/plugin/context.zig").HostApi = undefined;
    const bare: Delivery = .{
        .ctx = host.ctx(),
        .visitor = .{
            .from = .app,
        },
        .path = "/",
    };
    var sent = bare;
    sent.header_of = Headers.of;
    sent.source = &source;

    try std.testing.expect(bare.header("x-share-pass") == null);
    try std.testing.expect(bare.cookie("share_pass") == null);
    try std.testing.expectEqualStrings("def", sent.header("X-Share-Pass").?);
    try std.testing.expectEqualStrings("abc", sent.cookie("share_pass").?);
    try std.testing.expect(sent.cookie("none") == null);
}
