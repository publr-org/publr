//! Approvals: what an agent picked for a plugin that its session's mode leaves to its person
//! goes on the device's waiting approval, and the person approves it or refuses it, all of it
//! at once, as themselves. Sessions: each agent window and the mode its person chose.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "approval",
    .label = "Approvals",
    .area = .system,
    .summary = "Approvals: plugin permissions an agent asked for, for a person to approve",
    .details =
    \\A device (an agent) grants a plugin only what its session's mode lets it. A session is
    \\one agent window; its person chooses the mode: Always ask (nothing), Auto (low and
    \\medium) or Full access (everything they may grant, except data sealed with the site's
    \\key). What the mode leaves to the person goes on the device's waiting approval, in
    \\words; a new session's first approval asks everything and chooses the mode with it.
    \\The person approves the whole of it or refuses it (`approval approve`, `approval
    \\refuse`), as themselves; an approval or a mode is never made by a device.
    ,
};

pub const Summary = struct {
    id: []const u8,
    /// `waiting`, `approved` or `refused`.
    state: []const u8,
    /// The device that asked, as its person named it.
    device: []const u8,
    conversation_id: []const u8,
    items: u32,
    created_at: i64,
    /// Who decided, when someone has.
    decided_by: []const u8 = "",
    decided_at: i64 = 0,
    /// The agent session it was asked in; empty for none.
    session_id: []const u8 = "",
};

pub const Item = struct {
    position: u32,
    plugin: []const u8,
    /// The request, as the plugin's permissions name it (`users.read`).
    key: []const u8,
    /// What it lets the plugin do, in words.
    sentence: []const u8,
    /// `waiting`, `granted`, `refused` or `failed`.
    state: []const u8,
    message: []const u8 = "",
    /// `low`, `medium` or `high`, as the plugin asked it.
    tier: []const u8 = "high",
};

pub const example_summary: Summary = .{
    .id = "0190a1b2c3d40001a1b2c3d4",
    .state = "waiting",
    .device = "Claude Code on Ada's laptop",
    .conversation_id = "",
    .items = 1,
    .created_at = 1789650000000,
};

pub const example_item: Item = .{
    .position = 1,
    .plugin = "clinic_reports",
    .key = "users.read",
    .sentence = "Read every account: names, emails, roles",
    .state = "waiting",
};

pub const List = struct {
    pub const name = "approval.list";
    pub const description = "List the caller's approvals, newest first";
    pub const details =
        \\Only the waiting ones unless `all`. A person's own; a device's person's.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        all: bool = false,
        limit: u32 = 50,
        offset: u32 = 0,
    };
    pub const Out = struct {
        approvals: []const Summary,
        total: u32 = 0,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .approvals = &.{example_summary},
    };
    pub const field_docs: operation.Docs(In) = .{
        .all = "Decided ones too",
        .limit = "How many at most; 50 when omitted, up to 50",
        .offset = "How many to pass over first: the next page's start",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .approvals = "A page of the approvals, newest first",
        .total = "How many there are in all",
    };
};

pub const Get = struct {
    pub const name = "approval.get";
    pub const description = "Read an approval: what each plugin asks to be granted, in words";
    pub const details =
        \\The caller's own approvals only. An agent reads it to know whether its person has
        \\decided yet; without an id, a device reads the one waiting for its person, which is
        \\how Publr asks about an approval made in a branch.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8 = "",
    };
    pub const Out = struct {
        approval: Summary,
        items: []const Item,
        /// Where its person approves it, in the admin.
        path: []const u8,
        /// Its session has no mode yet: its person chooses one as they decide.
        choose_mode: bool = false,
    };
    pub const example: In = .{
        .id = example_summary.id,
    };
    pub const example_out: Out = .{
        .approval = example_summary,
        .items = &.{example_item},
        .path = "/admin/approvals/0190a1b2c3d40001a1b2c3d4",
    };
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id; empty: the one waiting that this device asked for",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .approval = "The approval",
        .items = "What it asks, in order",
        .path = "Where its person approves it",
        .choose_mode = "Its agent session has no mode yet: approving it chooses one (`mode`)",
    };
};

pub const Approve = struct {
    pub const name = "approval.approve";
    pub const description = "Grant everything an approval asks";
    pub const details =
        \\Every waiting request is granted, as the caller, each through `plugin.set_grant`. One
        \\that fails says why; the rest go on. Then the approval is decided. With `mode`, the
        \\agent session it was asked in takes that mode from now (`approval.set_mode`). A
        \\person only, never a device.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8,
        mode: []const u8 = "",
    };
    pub const Out = Get.Out;
    pub const example: In = .{
        .id = example_summary.id,
    };
    pub const example_out: Out = Get.example_out;
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id",
        .mode = "The mode for the session it was asked in: always_ask, auto or full_access",
    };
};

pub const TakeBack = struct {
    pub const name = "approval.take_back";
    pub const description = "Revoke everything an approved approval granted";
    pub const details =
        \\Each permission it granted is revoked from its plugin; the approval says it was
        \\taken back, by whom and when. A person only, never a device.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8,
    };
    pub const Out = Get.Out;
    pub const example: In = .{
        .id = example_summary.id,
    };
    pub const example_out: Out = Get.example_out;
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id",
    };
};

pub const Refuse = struct {
    pub const name = "approval.refuse";
    pub const description = "Grant nothing an approval asks";
    pub const details =
        \\Nothing is granted; the approval is decided. A person only, never a device.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8,
    };
    pub const Out = Get.Out;
    pub const example: In = .{
        .id = example_summary.id,
    };
    pub const example_out: Out = Get.example_out;
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id",
    };
};

/// One agent session: an agent window that asked its person something.
pub const Session = struct {
    id: []const u8,
    /// The device it works as, as its person named it.
    device: []const u8,
    device_id: []const u8 = "",
    /// `always_ask`, `auto` or `full_access`; empty while not chosen.
    mode: []const u8,
    started_at: i64,
    /// Who chose the mode, and when.
    chosen_by: []const u8 = "",
    chosen_at: i64 = 0,
    /// The plugins it asked its person about, comma-separated, and when it last asked.
    asked: []const u8 = "",
    last_asked_at: i64 = 0,
};

pub const example_session: Session = .{
    .id = "c41f0a9e2b7d4c18a0e5f3b6d2c9a714",
    .device = "Claude Code on Ada's laptop",
    .mode = "auto",
    .started_at = 1789650000000,
    .chosen_by = "0190a1b2c3d40001a1b2c3d5",
    .chosen_at = 1789650005000,
};

pub const Sessions = struct {
    pub const name = "approval.sessions";
    pub const description = "List the caller's agent sessions and their modes, newest first";
    pub const details =
        \\A session is one agent window (one MCP connection). Its mode decides what of a
        \\plugin's requests the agent grants itself: Always ask (nothing), Auto (low and
        \\medium), Full access (all its person may, except data sealed with the site's key).
        \\Listed once it has asked its person something. A person's own; a device's person's.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        limit: u32 = 50,
        offset: u32 = 0,
    };
    pub const Out = struct {
        sessions: []const Session,
        total: u32 = 0,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .sessions = &.{example_session},
        .total = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .limit = "How many at most; 50 when omitted, up to 50",
        .offset = "How many to pass over first: the next page's start",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .sessions = "A page of the sessions, newest first",
        .total = "How many there are in all",
    };
};

pub const SetMode = struct {
    pub const name = "approval.set_mode";
    pub const description = "Choose an agent session's mode";
    pub const details =
        \\From now on the session's agent grants itself what the mode lets it: `always_ask`
        \\(nothing; every request waits for you), `auto` (low and medium; high waits) or
        \\`full_access` (whatever you may grant, except data sealed with the site's key). The
        \\session's own person only, never a device: an agent cannot choose its own mode.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        session: []const u8,
        mode: []const u8,
    };
    pub const Out = Session;
    pub const example: In = .{
        .session = example_session.id,
        .mode = "auto",
    };
    pub const example_out: Out = example_session;
    pub const field_docs: operation.Docs(In) = .{
        .session = "The session's id",
        .mode = "always_ask, auto or full_access",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .id = "The session",
        .device = "The device it works as",
        .mode = "Its mode",
        .started_at = "When it first asked something",
        .chosen_by = "Who chose the mode",
        .chosen_at = "When",
        .device_id = "The device's id",
        .asked = "The plugins it asked its person about",
        .last_asked_at = "When it last asked",
    };
};
