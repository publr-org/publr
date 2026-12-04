//! Which providers a login page may offer: built-in and installed, those whose settings are
//! there.
const operation = @import("../../operation.zig");

/// A provider a login page offers: "Continue with <label>".
pub const Offered = struct {
    name: []const u8,
    label: []const u8,
    /// An SVG path on a 24 by 24 canvas.
    icon: []const u8,
    /// Where its button goes: `/auth/<name>`.
    path: []const u8,
    /// How it signs in: `redirect` and `proxy` read "Continue with <label>"; `ask` (an
    /// email or a number first) and `browser` (a passkey) show `label` as it is.
    way: []const u8 = "redirect",
};

pub const Providers = struct {
    pub const name = "identity.providers";
    pub const description = "The sign-in providers this site offers";
    pub const details =
        \\Anyone may call it: a login page asks it which buttons to show. A provider is
        \\offered when its plugin is built in or installed and on, every secret its plugin
        \\declares is set and its plugin says it is ready; one without them is left out, not
        \\broken. A provider that only a link leads to has no button and is not listed.
        \\Nothing is written.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const In = struct {};
    pub const Out = struct {
        providers: []const Offered,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .providers = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .providers = "Each offered provider: `name` (`github`), `label` (`GitHub`), `icon` " ++
            "(an SVG path on a 24 by 24 canvas), `path` (`/auth/github`) and `way` " ++
            "(`redirect`, `ask`, `browser` or `proxy`); empty with no provider plugin",
    };
};
