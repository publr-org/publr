//! An agent session: one agent window (one MCP connection), and the mode its person chose
//! for it, which decides what of a plugin's requests the agent grants itself and what waits
//! for the person.
const std = @import("std");
const Tier = @import("permission.zig").Tier;

pub const id_len_max: u32 = 64;

/// What the person chose for the session.
pub const Mode = enum {
    /// Every request the agent picks waits for the person.
    always_ask,
    /// Low and medium the agent picks are granted; high waits for the person.
    auto,
    /// Everything the agent picks is granted, as far as its person may go; data sealed with
    /// the site's key still waits for the person.
    full_access,

    pub fn text(mode: Mode) []const u8 {
        return @tagName(mode);
    }

    pub fn label(mode: Mode) []const u8 {
        std.debug.assert(@tagName(mode).len > 0);

        return switch (mode) {
            .always_ask => "Always ask",
            .auto => "Auto",
            .full_access => "Full access",
        };
    }
};

/// What a stored mode reads as: chosen, not chosen yet (empty), or a value this release
/// does not know, which is never read as either.
pub const Stored = union(enum) {
    not_chosen,
    chosen: Mode,
    unreadable,
};

pub fn parse(stored: []const u8) Stored {
    std.debug.assert(Mode.auto.text().len > 0);

    if (stored.len == 0) {
        return .not_chosen;
    }

    // A caller's text, any length: what names no mode is unreadable.
    if (stored.len > 64) {
        return .unreadable;
    }

    const mode = std.meta.stringToEnum(Mode, stored) orelse return .unreadable;

    return .{
        .chosen = mode,
    };
}

/// Which of the agent's picks wait for its person.
pub const Asking = enum {
    /// A new session: every pick waits, and its person chooses the mode with them.
    first,
    every,
    high,
    sealed,

    pub fn of(mode: Mode) Asking {
        std.debug.assert(@tagName(mode).len > 0);

        return switch (mode) {
            .always_ask => .every,
            .auto => .high,
            .full_access => .sealed,
        };
    }

    /// Whether a request of `tier` waits; `sealed` says whether it reaches data sealed with
    /// the site's key.
    pub fn asks(asking: Asking, tier: Tier, sealed: bool) bool {
        std.debug.assert(@tagName(tier).len > 0);

        return switch (asking) {
            .first, .every => true,
            .high => tier == .high,
            .sealed => sealed,
        };
    }

    /// Whether the agent grants low and medium requests itself.
    pub fn grants_low(asking: Asking) bool {
        std.debug.assert(@tagName(asking).len > 0);

        return asking == .high or asking == .sealed;
    }
};

/// A session id as a client sends it: what MCP's `Mcp-Session-Id` may hold.
pub fn valid_id(id: []const u8) bool {
    std.debug.assert(id_len_max > 0);

    if (id.len == 0 or id.len > id_len_max) {
        return false;
    }

    for (id) |char| {
        if (char < 0x21 or char > 0x7e) {
            return false;
        }
    }

    return true;
}

test "a stored mode reads as chosen, not chosen, or unreadable, never a default" {
    const long: [100]u8 = @splat('x');

    try std.testing.expectEqual(Stored.not_chosen, parse(""));
    try std.testing.expectEqual(Stored{
        .chosen = .full_access,
    }, parse("full_access"));
    try std.testing.expectEqual(Stored.unreadable, parse("everything"));
    try std.testing.expectEqual(Stored.unreadable, parse("Auto"));
    try std.testing.expectEqual(Stored.unreadable, parse(&long));
}

test "each mode asks its person for what it should" {
    try std.testing.expect(Asking.of(.always_ask).asks(.low, false));
    try std.testing.expect(!Asking.of(.auto).asks(.medium, false));
    try std.testing.expect(Asking.of(.auto).asks(.high, false));
    try std.testing.expect(!Asking.of(.full_access).asks(.high, false));
    try std.testing.expect(Asking.of(.full_access).asks(.low, true));
    try std.testing.expect(Asking.first.asks(.low, false));
    try std.testing.expect(!Asking.first.grants_low());
    try std.testing.expect(Asking.of(.full_access).grants_low());
}

test "a session id is printable ASCII, 1 to 64 bytes" {
    const long: [65]u8 = @splat('a');

    try std.testing.expect(valid_id("0190a1b2c3d4e5f6"));
    try std.testing.expect(!valid_id(""));
    try std.testing.expect(!valid_id("a b"));
    try std.testing.expect(!valid_id(&long));
}
