//! A plugin's connections to accounts elsewhere (OAuth 2): `connection.list`,
//! `connection.start`, `connection.finish`, `connection.remove`.
const operation = @import("../operation.zig");

pub const Listed = @import("../model/connection.zig").Listed;

const example_listed: Listed = .{
    .plugin = "calendar",
    .name = "calendar",
    .secret = "CALENDAR_TOKEN",
    .label = "Calendar",
    .status = "connected",
    .start = "/auth/calendar/calendar",
    .return_path = "/auth/calendar/calendar/back",
    .client_id = "CALENDAR_CLIENT_ID",
    .ready = true,
    .updated_at = 1789650000000,
};

pub const namespace: operation.Namespace = .{
    .name = "connection",
    .label = "Connections",
    .area = .system,
    .summary = "A plugin's connections to accounts elsewhere: approved once, kept as its secret",
    .details =
    \\A plugin declares a secret filled by connecting (`publr.Connected` in `.secrets`): the
    \\OAuth app's addresses, scopes, and the declared secrets holding its client id and
    \\secret; or its author's relay, which holds the author's app so nothing is set first.
    \\An administrator connects at `/auth/<plugin>/<name>`, approves at the
    \\provider, and comes back to `/auth/<plugin>/<name>/back`; core swaps the code for a
    \\token in queued work and keeps it sealed as that plugin's own secret, refreshed before
    \\a request naming it goes out once it has run out. The plugin writes `{secret:NAME}` as
    \\for any secret and never sees the token. Administrators only.
    ,
};

pub const List = struct {
    pub const name = "connection.list";
    pub const description = "List the plugins' connections and where each stands";
    pub const details =
        \\Every connection a plugin declares, installed or built in, or only `plugin`'s:
        \\`none` until connected, `connecting` while the swap waits, `connected`, or
        \\`failed` with the provider's reason. Never a token.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        plugin: []const u8 = "",
    };
    pub const Out = struct {
        connections: []const Listed,
    };
    pub const example: In = .{
        .plugin = "calendar",
    };
    pub const example_out: Out = .{
        .connections = &.{example_listed},
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "Only this plugin's; every plugin's when empty",
    };
};

pub const Start = struct {
    pub const name = "connection.start";
    pub const description = "The provider's address an administrator opens to connect";
    pub const details =
        \\Made by `/auth/<plugin>/<name>` with the state and PKCE challenge it keeps in the
        \\browser's cookie: the provider's address with the owner's own app once its client
        \\id is set, else the relay's start, which carries the challenge, never the verifier.
        \\Fails with `NotReady` with neither.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        plugin: []const u8,
        name: []const u8,
        return_url: []const u8,
        state: []const u8,
        code_challenge: []const u8,
    };
    pub const Out = struct {
        url: []const u8,
    };
    pub const example: In = .{
        .plugin = "calendar",
        .name = "calendar",
        .return_url = "https://admin.example.com/auth/calendar/calendar/back",
        .state = "0123456789abcdef01234567",
        .code_challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
    };
    pub const example_out: Out = .{
        .url = "http://localhost:47613/authorize?response_type=code",
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin that declares the connection",
        .name = "The connection's name",
        .return_url = "Where the provider sends the browser back",
        .state = "The round trip's state, checked on the way back",
        .code_challenge = "The PKCE S256 challenge",
    };
};

pub const Finish = struct {
    pub const name = "connection.finish";
    pub const description = "Keep the code the provider sent back and queue its swap";
    pub const details =
        \\Made by `/auth/<plugin>/<name>/back` once the state matched. The connection reads
        \\`connecting` until the queued swap answers.
    ;
    pub const kind: operation.Kind = .write;
    pub const secret = .{ "code", "verifier" };
    pub const In = struct {
        plugin: []const u8,
        name: []const u8,
        code: []const u8,
        verifier: []const u8,
        return_url: []const u8,
    };
    pub const Out = Listed;
    pub const example: In = .{
        .plugin = "calendar",
        .name = "calendar",
        .code = "4/0AbC",
        .verifier = "0123456789abcdef0123456789abcdef0123456789abcdef",
        .return_url = "https://admin.example.com/auth/calendar/calendar/back",
    };
    pub const example_out: Out = example_listed;
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin that declares the connection",
        .name = "The connection's name",
        .code = "The code the provider sent back",
        .verifier = "The PKCE verifier the round trip kept",
        .return_url = "The return address the start sent, sent again with the code",
    };
};

pub const Remove = struct {
    pub const name = "connection.remove";
    pub const description = "Disconnect: forget a connection's tokens";
    pub const details =
        \\The plugin's requests naming its token are then refused as missing until someone
        \\connects again. The account at the provider keeps its approval until revoked there.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        plugin: []const u8,
        name: []const u8,
    };
    pub const Out = struct {
        removed: bool,
    };
    pub const example: In = .{
        .plugin = "calendar",
        .name = "calendar",
    };
    pub const example_out: Out = .{
        .removed = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin that declares the connection",
        .name = "The connection's name",
    };
};
