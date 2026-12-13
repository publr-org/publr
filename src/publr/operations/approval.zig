//! Approvals: what an agent asked a plugin to be granted that only a person may grant. A
//! device (an agent) grants a plugin's low and medium requests it picks; a high one (reading
//! sensitive data, managing users, private files...) goes on the device's waiting approval
//! for its person, who allows all of it or none, as themselves.
const std = @import("std");
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "approval",
    .label = "Approvals",
    .area = .system,
    .summary = "Approvals: plugin permissions an agent asked for, for a person to approve",
    .details =
    \\A device (an agent) never grants a plugin a high-tier permission. When it enables a
    \\plugin or grants one of its requests, the low and medium requests it picks are granted
    \\and each high one goes on the device's waiting approval instead, in words, for its
    \\person. The person allows all of it (`approval approve`) or none (`approval refuse`),
    \\as themselves; never a device.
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
    /// Why the plugin asks, in its own words.
    reason: []const u8 = "",
    /// The domains it would reach (`http.fetch`), comma-separated; empty for any other.
    reaches: []const u8 = "",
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
    .plugin = "courier",
    .key = "http.fetch",
    .sentence = "Send requests to api.example.com",
    .state = "waiting",
    .reason = "Sends the requests it is asked to",
    .reaches = "api.example.com",
};

/// The example approval once Ada decided it: `state`, with its one item `item_state`.
fn decided(comptime state: []const u8, comptime item_state: []const u8) Get.Out {
    comptime std.debug.assert(state.len > 0);

    comptime var summary = example_summary;
    comptime var item = example_item;

    summary.state = state;
    summary.decided_by = "0190a1b2c3d40002a1b2c3d4";
    summary.decided_at = 1789650060000;
    item.state = item_state;

    const items = [_]Item{item};

    return .{
        .approval = summary,
        .items = &items,
        .path = Get.example_out.path,
    };
}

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
    };
};

pub const Approve = struct {
    pub const name = "approval.approve";
    pub const description = "Grant what an approval asks, for every plugin or those named";
    pub const details =
        \\Every waiting request is granted (only those of the `plugins` named, when given; the
        \\rest refused), as the caller, each through `plugin.set_grant`. One
        \\that fails says why; the rest go on. Then the approval is decided. A person only,
        \\never a device.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8,
        plugins: ?[]const []const u8 = null,
    };
    pub const Out = Get.Out;
    pub const example: In = .{
        .id = example_summary.id,
    };
    pub const example_out: Out = decided("approved", "granted");
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id",
        .plugins = "The plugins allowed, by name; the others' requests are refused. " ++
            "All when omitted",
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
    pub const example_out: Out = decided("refused", "refused");
    pub const field_docs: operation.Docs(In) = .{
        .id = "The approval's id",
    };
};
