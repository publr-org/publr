//! What a plugin's keys and rules operations take and answer: `.access_keys` and
//! `.access_rules` on `publr.plugin.define`, asked by core when a read meets access.

/// What a plugin's keys operation (`.access_keys`) and its rules' operations
/// (`.access_rules`) are told. A static rule is told no reader and no request.
pub const Asked = struct {
    /// The rule asked, `<plugin>.<rule>`; empty when asked for keys.
    rule: []const u8 = "",
    /// The records asked about, at most 256 at a time; empty when asked for keys.
    ids: []const []const u8 = &.{},
    /// The reader's account, empty when not signed in, and their roles.
    user: []const u8 = "",
    roles: []const []const u8 = &.{},
    /// The visitor's stable id, the address they came from, the other site that sent them
    /// and the `Cookie` header, from the site's own pages.
    visitor: []const u8 = "",
    address: []const u8 = "",
    referer: []const u8 = "",
    cookies: []const u8 = "",
    /// The app the request came through.
    app: []const u8 = "",
};

/// A keys operation's answer: the keys the reader holds by the plugin's own names (`gold`),
/// which rows and type defaults name as `<plugin>:gold`.
pub const Keys = struct {
    keys: []const []const u8 = &.{},
};

/// A rule operation's answer: which of the ids it was asked about it opens.
pub const Opened = struct {
    open: []const []const u8 = &.{},
};

/// Whether a rule answers every visitor alike (`static`: built into pages, asked again after
/// `access.rule_changed`) or depends on who reads (`dynamic`: asked on each read).
pub const RuleKind = enum { static, dynamic };
