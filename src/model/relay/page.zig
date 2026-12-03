//! The relay's own pages: the one before the provider, naming the site the account goes to
//! (Continue, Cancel), so a link someone else made never passes silently; and the one for a
//! link or return that does not hold. Everything shown is escaped.

const std = @import("std");
const relay = @import("../relay.zig");

/// What the page before the provider shows and carries on.
pub const Ask = struct {
    /// `Google`.
    label: []const u8,
    /// The site's host: `shop.example`.
    site: []const u8,
    start: relay.Start,
    /// The cookie's nonce, sent back with Continue.
    nonce: []const u8,
    /// Where Cancel goes: the site's return, declined.
    cancel_url: []const u8,
};

const head =
    \\<!doctype html><html lang="en"><head><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<meta name="referrer" content="no-referrer"><title>
;
const style =
    \\</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:28rem;margin:4rem auto;
    \\padding:0 1rem;color:#18181b}h1{font-size:1.25rem}strong{word-break:break-all}
    \\button,a.cancel{font:inherit;padding:.5rem 1rem;border-radius:.375rem;margin-right:.5rem}
    \\button{background:#18181b;color:#fff;border:0;cursor:pointer}
    \\a.cancel{color:#18181b;border:1px solid #d4d4d8;text-decoration:none;display:inline-block}
    \\p.small{color:#52525b;font-size:.875rem}</style></head><body>
;

/// The page before the provider.
pub fn ask(arena: std.mem.Allocator, asked: Ask) ![]const u8 {
    std.debug.assert(asked.site.len > 0);
    std.debug.assert(asked.nonce.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    try writer.writeAll(head);
    try writer.print("Connect {f}", .{escaped(asked.label)});
    try writer.writeAll(style);
    try writer.print("<h1>Connect your {f} account to <strong>{f}</strong>?</h1>", .{
        escaped(asked.label),
        escaped(asked.site),
    });
    try writer.print("<p>{f} will be able to use your {f} account as the next screen " ++
        "describes.</p>", .{ escaped(asked.site), escaped(asked.label) });
    try writer.print("<p class=\"small\">Continue only if you started this on " ++
        "<strong>{f}</strong> yourself.</p>", .{escaped(asked.site)});
    try writer.writeAll("<form method=\"post\">");
    try hidden(writer, "return", asked.start.return_url);
    try hidden(writer, "state", asked.start.state);
    try hidden(writer, "code_challenge", asked.start.code_challenge);
    try hidden(writer, "scope", asked.start.scope);
    try hidden(writer, "nonce", asked.nonce);
    try writer.print("<button type=\"submit\">Continue</button><a class=\"cancel\" " ++
        "href=\"{f}\">Cancel</a></form></body></html>", .{escaped(asked.cancel_url)});

    return out.written();
}

fn hidden(writer: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(value.len <= 64 << 10);

    try writer.print("<input type=\"hidden\" name=\"{s}\" value=\"{f}\">", .{
        name,
        escaped(value),
    });
}

/// The page for a link or a return that does not hold: nothing carried on.
pub fn refused(arena: std.mem.Allocator, reason: []const u8) ![]const u8 {
    std.debug.assert(reason.len > 0);
    std.debug.assert(reason.len <= 256);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;

    try writer.writeAll(head);
    try writer.writeAll("Not connected");
    try writer.writeAll(style);
    try writer.print("<h1>Not connected</h1><p>{f}</p><p class=\"small\">Start again from " ++
        "your site's admin.</p></body></html>", .{escaped(reason)});

    return out.written();
}

const Escaped = struct {
    text: []const u8,

    pub fn format(self: Escaped, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        std.debug.assert(self.text.len <= 64 << 10);

        for (self.text) |char| {
            switch (char) {
                '&' => try writer.writeAll("&amp;"),
                '<' => try writer.writeAll("&lt;"),
                '>' => try writer.writeAll("&gt;"),
                '"' => try writer.writeAll("&quot;"),
                '\'' => try writer.writeAll("&#39;"),
                else => try writer.writeByte(char),
            }
        }
    }
};

fn escaped(text: []const u8) Escaped {
    std.debug.assert(text.len <= 64 << 10);

    return .{
        .text = text,
    };
}

test "the page names the site, carries the start on, and escapes what it shows" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const html = try ask(arena, .{
        .label = "Google <Cal>",
        .site = "shop.example",
        .start = .{
            .return_url = "https://shop.example/auth/b/g/back",
            .state = "s",
            .code_challenge = "c",
            .scope = "a \"b\"",
        },
        .nonce = "n",
        .cancel_url = "https://shop.example/auth/b/g/back?error=access_denied&state=s",
    });

    try std.testing.expect(std.mem.indexOf(u8, html, "<strong>shop.example</strong>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Google &lt;Cal&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "value=\"a &quot;b&quot;\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<Cal>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "access_denied&amp;state=s") != null);

    const no = try refused(arena, "The link ran <out>");
    try std.testing.expect(std.mem.indexOf(u8, no, "ran &lt;out&gt;") != null);
}
