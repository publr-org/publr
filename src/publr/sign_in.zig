//! Sign-in providers: a "Continue with X" button on the login pages, from a built-in or an
//! installed plugin alike, listed in `define(.sign_in_providers = &.{...})`. Each step is one
//! of the plugin's own operations, run by core as the system on the plugin's behalf. Core
//! makes the state and the PKCE pair, mints and redeems one-time links, draws the asking and
//! passkey pages, and decides whose account the claims are; the plugin only knows how to
//! check who someone is.
/// How many providers a login page holds.
pub const providers_max: u32 = 16;
/// How long the exchange may take, all its requests together: the visitor waits on it.
pub const exchange_ms_max: u32 = 10_000;
/// What a first step asks for: `email`, `phone` or `text`.
pub const Field = @import("model/sign_in.zig").Field;

/// A provider as a plugin declares it. Every step names an operation of the plugin's own
/// `.operations`, made with `publr.operation.define` on the shapes below.
pub const SignInProvider = struct {
    /// In identity rows: `[a-z][a-z0-9_]*`, at most 96, under the plugin's name
    /// (`auth_github`).
    name: []const u8,
    /// Its part of `/auth/<path>` and `/auth/<path>/callback`, named for the service
    /// (`github`): the callback the service's console holds. Left out: the name. A path
    /// another provider has fails the build, or refuses the installed plugin.
    path: []const u8 = "",
    /// On its button: "GitHub", "Email me a link"; 1 to 32 characters.
    label: []const u8,
    /// The provider's mark: the `d` of one path on a 24 by 24 canvas, filled with the
    /// button's text colour. Brand marks are the plugin's to ship, never the icon set's.
    icon: []const u8,
    /// Whether it can be offered now: `Offer` in, `Available` out. Left out: offered once
    /// every secret the plugin declares is set.
    available: ?type = null,
    /// Sent to the provider and back: `Authorize` in, `Location` out.
    authorize: ?type = null,
    /// Asked for an email or a number first, then sent a link.
    ask: ?Ask = null,
    /// A prompt in the browser (a passkey).
    browser: ?Browser = null,
    /// Who the code that came back stands for: `Callback` in, `Claims` out. The one step of
    /// a sign-in that may reach another server: only the plugin's `http.fetch` domains,
    /// within `exchange_ms_max`. `BadCredentials` when the code is refused; any error fails
    /// the sign-in ("Try again"). With none of `authorize`, `ask` and `browser`, the
    /// provider has no button: only a link someone made (`identity.sign_in_link`) leads in.
    exchange: ?type = null,
    /// Who the person is, read from a header a proxy in front of the site puts on every
    /// request (an identity-aware proxy), in place of a button and an exchange.
    from_request: ?FromRequest = null,
};

pub const Ask = struct {
    /// What the page asks for, and how core checks it before `send` sees it.
    field: Field,
    /// The input's label: "Your email".
    label: []const u8,
    /// Delivers the link core made (an email, a text): `Send` in, `Sent` out.
    send: type,
};

pub const Browser = struct {
    /// What the browser's passkey prompt is given: `Challenge` in, `Prompt` out.
    options: type,
};

pub const FromRequest = struct {
    /// The request header it reads, lower case: `x-goog-iap-jwt-assertion`.
    header: []const u8,
    /// The person the header names, when it checks out: `Header` in, `Read` out. A deciding
    /// step: no outside calls, only the plugin's own stored data.
    read: type,
    /// What someone the proxy let through gets when no account holds them: `Claims` in,
    /// `Member` out. Left out: accounts are only made by an administrator.
    organization_member: ?type = null,
};

/// What `available` is asked.
pub const Offer = struct {
    /// The provider asked about
    provider: []const u8 = "",

    pub const field_docs = .{
        .provider = "The provider asked about",
    };
};

/// Whether the provider can be offered now: its settings are there.
pub const Available = struct {
    /// Offered on the login pages
    available: bool,

    pub const field_docs = .{
        .available = "Offered on the login pages",
    };
};

/// Where the provider must send the browser back, and the two values it must carry.
pub const Authorize = struct {
    /// `<origin>/auth/<provider>/callback`
    callback_url: []const u8,
    /// Sent along and checked when the browser comes back
    state: []const u8,
    /// `base64url(sha256(verifier))`, passed as `code_challenge` with `S256`
    code_challenge: []const u8,

    pub const field_docs = .{
        .callback_url = "`<origin>/auth/<provider>/callback`",
        .state = "Sent along and checked when the browser comes back",
        .code_challenge = "`base64url(sha256(verifier))`, passed as `code_challenge` with `S256`",
    };
};

/// Where to send the browser.
pub const Location = struct {
    /// The provider's sign-in page
    url: []const u8,

    pub const field_docs = .{
        .url = "The provider's sign-in page",
    };
};

/// What `ask.send` delivers: the value the person typed, as the field takes it, and the
/// one-time link core made for it.
pub const Send = struct {
    /// The provider sending
    provider: []const u8 = "",
    /// What the person typed: an email in lower case, a phone number of digits
    value: []const u8,
    /// The address that signs them in: single use, for 15 minutes, from any browser
    link: []const u8,
    /// The link's code alone
    code: []const u8,

    pub const field_docs = .{
        .provider = "The provider sending",
        .value = "What the person typed: an email in lower case, a phone number of digits",
        .link = "The address that signs them in: single use, for 15 minutes, from any browser",
        .code = "The link's code alone",
    };
};

/// What `ask.send` answers.
pub const Sent = struct {
    /// Whether anything was sent; false still shows the person the same page
    sent: bool = true,

    pub const field_docs = .{
        .sent = "Whether anything was sent; false still shows the person the same page",
    };
};

/// What `browser.options` is given for the passkey prompt.
pub const Challenge = struct {
    /// The provider asking
    provider: []const u8 = "",
    /// Random bytes for this prompt, base64url: the signature covers them
    challenge: []const u8,
    /// The site's host, the passkeys' relying party
    site: []const u8,
    /// The page's origin: `https://example.com`
    origin: []const u8,
    /// The account signed in when adding a passkey to it; empty when signing in
    user: []const u8 = "",
    /// That account's email, the passkey's name in the person's keychain
    email: []const u8 = "",

    pub const field_docs = .{
        .provider = "The provider asking",
        .challenge = "Random bytes for this prompt, base64url: the signature covers them",
        .site = "The site's host, the passkeys' relying party",
        .origin = "The page's origin: `https://example.com`",
        .user = "The account signed in when adding a passkey to it; empty when signing in",
        .email = "That account's email, the passkey's name in the person's keychain",
    };
};

/// What the passkey prompt asks for; core makes the browser's options from it.
pub const Prompt = struct {
    /// `create` adds a passkey to the account signed in, `get` signs in with one
    mode: []const u8,
    /// The passkeys it may use (`get`, empty: any for this site) or must not make again
    /// (`create`), by credential id, base64url
    credentials: []const []const u8 = &.{},
    /// The account's id at the plugin, base64url (`create`): what a passkey answers with
    user_handle: []const u8 = "",
    /// The passkey's name in the person's keychain (`create`): their email
    user_name: []const u8 = "",

    pub const field_docs = .{
        .mode = "`create` adds a passkey to the account signed in, `get` signs in with one",
        .credentials = "The passkeys it may use (`get`, empty: any for this site) or must " ++
            "not make again (`create`), by credential id, base64url",
        .user_handle = "The account's id at the plugin, base64url (`create`): what a " ++
            "passkey answers with",
        .user_name = "The passkey's name in the person's keychain (`create`): their email",
    };
};

/// What the browser's passkey prompt answered, binary values base64url.
pub const Passkey = struct {
    /// The credential's id
    id: []const u8,
    /// The client data the browser signed over: its challenge, origin and type
    client_data: []const u8,
    /// The authenticator's data: the relying party's hash, flags, the sign count
    authenticator_data: []const u8,
    /// The signature over the authenticator's data and the client data's hash (`get`)
    signature: []const u8 = "",
    /// The account's handle the passkey was made with (`get`)
    user_handle: []const u8 = "",
    /// The new passkey's public key, SubjectPublicKeyInfo (`create`)
    public_key: []const u8 = "",
    /// The public key's COSE algorithm (`create`): -7 for ES256
    algorithm: i32 = 0,

    pub const field_docs = .{
        .id = "The credential's id",
        .client_data = "The client data the browser signed over: its challenge, origin " ++
            "and type",
        .authenticator_data = "The authenticator's data: the relying party's hash, flags, " ++
            "the sign count",
        .signature = "The signature over the authenticator's data and the client data's " ++
            "hash (`get`)",
        .user_handle = "The account's handle the passkey was made with (`get`)",
        .public_key = "The new passkey's public key, SubjectPublicKeyInfo (`create`)",
        .algorithm = "The public key's COSE algorithm (`create`): -7 for ES256",
    };
};

/// What `exchange` swaps for who the person is.
pub const Callback = struct {
    /// The provider called
    provider: []const u8 = "",
    /// `<origin>/auth/<provider>/callback`
    callback_url: []const u8 = "",
    /// The provider's code, or a one-time link's; empty after a passkey prompt
    code: []const u8 = "",
    /// The PKCE verifier after a redirect; the challenge after a passkey prompt
    code_verifier: []const u8 = "",
    /// What the person typed at the first step, for a link core made from it
    value: []const u8 = "",
    /// The account signed in, when a passkey is being added to it
    user: []const u8 = "",
    /// What the passkey prompt answered
    passkey: ?Passkey = null,
    /// The site's host the passkey prompt ran on
    site: []const u8 = "",
    /// The page's origin the passkey prompt ran on
    origin: []const u8 = "",

    pub const field_docs = .{
        .provider = "The provider called",
        .callback_url = "`<origin>/auth/<provider>/callback`",
        .code = "The provider's code, or a one-time link's; empty after a passkey prompt",
        .code_verifier = "The PKCE verifier after a redirect; the challenge after a passkey prompt",
        .value = "What the person typed at the first step, for a link core made from it",
        .user = "The account signed in, when a passkey is being added to it",
        .passkey = "What the passkey prompt answered",
        .site = "The site's host the passkey prompt ran on",
        .origin = "The page's origin the passkey prompt ran on",
    };
};

/// Who the person is, as the provider says: core maps it to an account.
pub const Claims = struct {
    /// The provider's `name`; anything else is refused
    provider: []const u8,
    /// The person's stable id at the provider
    subject: []const u8,
    /// Their email
    email: ?[]const u8 = null,
    /// Whether the provider verified `email`
    verified: bool = false,
    /// Their name
    name: ?[]const u8 = null,
    /// A picture's address
    avatar: ?[]const u8 = null,

    pub const field_docs = .{
        .provider = "The provider's `name`; anything else is refused",
        .subject = "The person's stable id at the provider",
        .email = "Their email",
        .verified = "Whether the provider verified `email`",
        .name = "Their name",
        .avatar = "A picture's address",
    };
};

/// The header `from_request.read` checks.
pub const Header = struct {
    /// The provider asked
    provider: []const u8 = "",
    /// The header's value
    value: []const u8,

    pub const field_docs = .{
        .provider = "The provider asked",
        .value = "The header's value",
    };
};

/// What `from_request.read` answers.
pub const Read = struct {
    /// Who the header names; null when it does not check out
    claims: ?Claims = null,

    pub const field_docs = .{
        .claims = "Who the header names; null when it does not check out",
    };
};

/// What `from_request.organization_member` answers.
pub const Member = struct {
    /// The roles for a new account (empty: none, waiting for an administrator); null: no
    /// account is made
    roles: ?[]const []const u8 = null,

    pub const field_docs = .{
        .roles = "The roles for a new account (empty: none, waiting for an administrator); " ++
            "null: no account is made",
    };
};
