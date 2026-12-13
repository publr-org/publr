//! One-time sign-in links: made when someone asks a provider for one (`identity.ask`) or by
//! the provider's plugin (`identity.sign_in_link`), used once (`identity.use_link`).
const operation = @import("../../operation.zig");

pub const Ask = struct {
    pub const name = "identity.ask";
    pub const description = "Send someone a sign-in link through a provider that asks first";
    pub const details =
        \\Administrators, and the system: `POST /auth/<provider>` calls it with what the
        \\person typed (an email, a phone number) and the address the link opens. The value is
        \\checked as the provider's field takes it, a link is made (single use, 15 minutes,
        \\any browser), and the provider's `send` step delivers it. Whether or not an account
        \\holds the value, the answer is the same: the person is told to check their inbox.
        \\A few asks from one address, or for one value, then each waits longer.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        provider: []const u8,
        value: []const u8,
        /// `<origin>`: where `/auth/<provider>/callback` is reached.
        origin: []const u8,
        next: []const u8 = "/",
    };
    pub const Out = struct {
        sent: bool,
        value: []const u8,
    };
    pub const example: In = .{
        .provider = "doorman_link",
        .value = "ada@example.com",
        .origin = "https://example.com",
        .next = "/account",
    };
    pub const example_out: Out = .{
        .sent = true,
        .value = "ada@example.com",
    };
    pub const field_docs: operation.Docs(In) = .{
        .provider = "The provider asked, one with an `ask` step: `magic_link`",
        .value = "What the person typed",
        .origin = "The site's origin the link opens: `https://example.com`",
        .next = "A path on this site to go to once signed in",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .sent = "Always true: nothing tells whether an account holds the value",
        .value = "The value as the provider's field took it: an email in lower case",
    };
};

pub const SignInLink = struct {
    pub const name = "identity.sign_in_link";
    pub const description = "Make a one-time link that signs someone in through a provider";
    pub const details =
        \\Administrators, and the system on a provider plugin's behalf (Cloud's environments
        \\hand a signed-in administrator to another copy this way). The link works once,
        \\from any browser, for 15 minutes; the provider's `exchange` is given `value` and
        \\says who it is. Opening it signs in at once, with no page to confirm.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        provider: []const u8,
        value: []const u8,
    };
    pub const Out = struct {
        code: []const u8,
        path: []const u8,
        expires_at: i64,
    };
    pub const example: In = .{
        .provider = "doorman_link",
        .value = "ada@example.com",
    };
    pub const example_out: Out = .{
        .code = "Xb3k9Qe0v1sR7mPq2LzT5yNw8HcJd4FgA6oUiE_K-Rs",
        .path = "/auth/doorman_link/callback?code=Xb3k9Qe0v1sR7mPq2LzT5yNw8HcJd4FgA6oUiE_K-Rs",
        .expires_at = 1792232000000,
    };
    pub const field_docs: operation.Docs(In) = .{
        .provider = "The provider the link signs in with",
        .value = "What the provider's `exchange` is told: an email, an id",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .code = "The link's code; treat it like a password",
        .path = "The link, a path on this site",
        .expires_at = "When it stops working, Unix milliseconds",
    };
};

pub const UseLink = struct {
    pub const name = "identity.use_link";
    pub const description = "Use up a one-time sign-in link and read what it was made for";
    pub const details =
        \\Administrators, and the system: `/auth/<provider>/callback` calls it when a link
        \\comes back, before the provider's `exchange`. A link works once: used, expired, or
        \\made for another provider, it is `wrong email or password`.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        provider: []const u8,
        code: []const u8,
    };
    pub const Out = struct {
        value: []const u8,
        asked: bool,
    };
    pub const example: In = .{
        .provider = "doorman_link",
        .code = "Xb3k9Qe0v1sR7mPq2LzT5yNw8HcJd4FgA6oUiE_K-Rs",
    };
    pub const example_out: Out = .{
        .value = "ada@example.com",
        .asked = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .provider = "The provider the link came back to",
        .code = "The link's code",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .value = "What the link was made for",
        .asked = "Whether the person asked for it at a provider's first step",
    };
};
