//! One of a plugin's names it renamed (`.renamed`): what the site kept under the old name
//! moves to the new one, once.

/// The kinds of name whose data moves.
pub const Kind = enum {
    role,
    user_type,
    secret,
    dimension,
    sign_in_provider,
    provider,
};

/// `.{ .kind = .role, .from = "customer", .to = "shop_customer" }`: `to` is a name the
/// plugin declares now, `from` the name it had.
pub const Renamed = struct {
    kind: Kind,
    from: []const u8,
    to: []const u8,
};
