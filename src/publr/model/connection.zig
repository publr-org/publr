//! What a plugin declares on a secret a connection fills: `publr.Connected(.{ ... })`.

pub const Connection = struct {
    /// The last part of its addresses: `/auth/<plugin>/<name>`, `/auth/<plugin>/<name>/back`.
    name: []const u8,
    /// Where the owner approves: `https://accounts.google.com/o/oauth2/v2/auth`.
    authorize_url: []const u8,
    /// Where core swaps the code, and a refresh token, for a token.
    token_url: []const u8,
    /// What it asks to reach, as the provider names it.
    scopes: []const []const u8 = &.{},
    /// The declared secret holding the OAuth app's client id. It travels in the address the
    /// browser opens, as OAuth requires: a client id is not a secret to the provider.
    client_id: []const u8,
    /// The declared secret holding the OAuth app's client secret; empty for none.
    client_secret: []const u8 = "",
    /// Added to the authorize address as the provider documents:
    /// `access_type=offline&prompt=consent`.
    params: []const u8 = "",
    /// The admin page the owner lands on after; the plugin's page in Plugins when empty.
    back: []const u8 = "",
};

/// A plugin's connection as `connection.list` answers it: never a token.
pub const Listed = struct {
    plugin: []const u8,
    name: []const u8,
    /// The secret it fills, and that secret's label.
    secret: []const u8,
    label: []const u8,
    /// `none`, `connecting`, `connected` or `failed`.
    status: []const u8,
    /// Why it failed, in the provider's words; empty otherwise.
    message: []const u8 = "",
    /// Where to start connecting: `/auth/<plugin>/<name>`.
    start: []const u8,
    /// The address to register as the OAuth app's return: `/auth/<plugin>/<name>/back`
    /// on this site's admin.
    return_path: []const u8,
    /// The declared secret holding its OAuth app's client id.
    client_id: []const u8,
    /// The admin page the owner lands on after connecting; empty for the plugin's page.
    back: []const u8 = "",
    /// Whether its client id is set: without it Connect cannot start.
    ready: bool,
    updated_at: i64 = 0,
};
