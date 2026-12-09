//! Notifications: what the people in the admin are told, under the bell at the top right.
//! Two kinds in one list: a message a plugin or core sends (`notification.send`, a title, a
//! short text, where it leads, for a person, a role or everyone), and each run of background
//! work (`work.start`) shown live. Read per person: opening the list reads what it showed.
const operation = @import("../operation.zig");

pub const title_len_max: u32 = 120;
pub const text_len_max: u32 = 500;
pub const link_len_max: u32 = 500;

pub const namespace: operation.Namespace = .{
    .name = "notification",
    .label = "Notifications",
    .area = .system,
    .summary = "What the people in the admin are told: messages, and background work as it runs",
    .details =
    \\A message is sent once, by a plugin or core, in the write of what it tells of, to a
    \\person, a role or everyone in the admin. Runs of background work show beside them, live,
    \\to the person who started each (or the administrators). Each person reads their own: what
    \\came, started or ended after they last opened the list is unread.
    ,
};

/// One line under the bell: a message, or a run of background work.
pub const Notification = struct {
    /// `message-<id>` or `work-<id>`: unique across both kinds.
    key: []const u8,
    /// `message` or `work`.
    kind: []const u8,
    /// A message's title; a run's label.
    title: []const u8,
    /// A message's text; what started a run.
    text: []const u8,
    /// Where it leads: a message's own link; a run's page.
    link: []const u8,
    /// The plugin that sent it or runs it; empty for core.
    owner: []const u8,
    /// When it became news: sent; a run two seconds in, then again when it ended.
    at: i64,
    unread: bool,
    /// A run's `running`, `done`, `failed` or `stopped`; empty for a message.
    state: []const u8 = "",
    done: i64 = 0,
    total: i64 = 0,
    failed: i64 = 0,
    elapsed_ms: i64 = 0,
};

pub const Send = struct {
    pub const name = "notification.send";
    pub const plugins_too = true;
    pub const description = "Tell people in the admin something, under the bell";
    pub const details =
        \\To one person (`person`, an account's id), everyone holding a role (`role`), or
        \\everyone in the admin (neither). Sent in the write of the call that sends it: kept only
        \\when that write is. `link` is a path on the site (`/admin/...`) or an https address.
        \\The sender is the calling plugin, core for anyone else. Administrators, and plugins.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        title: []const u8,
        text: []const u8 = "",
        link: []const u8 = "",
        person: []const u8 = "",
        role: []const u8 = "",
    };
    pub const Out = struct {
        id: i64,
    };
    pub const example: In = .{
        .title = "Payment provider refused the key",
        .text = "Card payments stop until a new key is saved.",
        .link = "/admin/settings/providers",
        .role = "administrator",
    };
    pub const example_out: Out = .{
        .id = 3,
    };
    pub const field_docs: operation.Docs(In) = .{
        .title = "What it says, up to 120 characters",
        .text = "More, up to 500 characters",
        .link = "Where it leads: a path on the site or an https address",
        .person = "The account it is for; empty for a role or everyone",
        .role = "The role it is for; empty for a person or everyone",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .id = "The notification's id",
    };
};

pub const Now = struct {
    pub const name = "notification.now";
    pub const open = true;
    pub const example_signed_in = true;
    pub const description = "The caller's notifications: messages and background work";
    pub const details =
        \\The latest ten for the caller, runs still going first, each with whether it is
        \\unread: sent, started or ended since the caller last read them (`notification.read`).
        \\Runs show once they went on for two seconds. Changes nothing. Anyone signed in to the
        \\admin, for their own.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        notifications: []const Notification,
        /// How many are unread.
        unread: u32,
        /// When the newest of those listed became news: what `notification.read` takes.
        news_ms: i64,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .notifications = &.{.{
            .key = "work-7",
            .kind = "work",
            .title = "Rebuilding pages",
            .text = "Templates changed",
            .link = "/admin/settings/background-work/7",
            .owner = "",
            .at = 1_790_000_002_000,
            .unread = true,
            .state = "running",
            .done = 120,
            .total = 4300,
            .elapsed_ms = 42_000,
        }},
        .unread = 1,
        .news_ms = 1_790_000_002_000,
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .notifications = "Each: its kind, title, text, link and sender, when it became news, " ++
            "whether unread; a run's state, done of total, failed count and time",
        .unread = "How many are unread",
        .news_ms = "When the newest listed became news: what notification.read takes as upto_ms",
    };
};

pub const Read = struct {
    pub const name = "notification.read";
    pub const open = true;
    pub const example_signed_in = true;
    pub const description = "Mark the caller's notifications read";
    pub const details =
        \\For the caller alone: what came, started or ended until `upto_ms` (the `news_ms` of
        \\the `notification.now` the caller showed; now when left out) is no longer unread.
        \\Anyone signed in to the admin, for their own.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        /// Read up to this moment; 0 for now.
        upto_ms: i64 = 0,
    };
    pub const Out = struct {};
    pub const example: In = .{};
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .upto_ms = "Read up to this moment, the news_ms of the list shown; now when left out",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};
