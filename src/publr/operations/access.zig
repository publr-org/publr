//! Who a record or a file is open to: rows of who and a status. Reads only ask whether a
//! matching row is live; time and lifecycle move statuses (a queued job, a transition).
const operation = @import("../operation.zig");

/// One row as the access operations answer it.
pub const Row = struct {
    id: []const u8,
    /// The record or file it opens.
    record: []const u8,
    /// `anyone`, `signed_in`, `role:<name>` or `person:<user id>`.
    who: []const u8,
    status: []const u8,
    /// Whether its status opens the record now.
    live: bool,
    created_at: i64,
    updated_at: i64,
};

/// A status rows may take, as `access.statuses` answers it.
pub const Status = struct {
    id: []const u8,
    label: []const u8,
    live: bool,
    /// The plugin that added it; empty for core's.
    owner: []const u8 = "",
};

pub const Move = struct {
    from: []const u8,
    to: []const u8,
    label: []const u8,
};

pub const unknown_status: operation.Failure = .{
    .name = "UnknownStatus",
    .status = 400,
    .message = "No such access status: core's or one a plugin adds",
};

pub const not_a_move: operation.Failure = .{
    .name = "NotAMove",
    .status = 409,
    .message = "Access does not move between these statuses",
};

const example_row: Row = .{
    .id = "0000019a1b2c3d4e5f607182",
    .record = "a1b2c3d4e5f60718293a4b5c",
    .who = "role:courses.yoga",
    .status = "scheduled",
    .live = false,
    .created_at = 1767225600000,
    .updated_at = 1767225600000,
};

pub const namespace: operation.Namespace = .{
    .name = "access",
    .label = "Access",
    .area = .content,
    .summary = "Who a record or a file is open to beyond its type's default",
    .details =
    \\A type's default says who reads its live records (Public, or the `access` list in
    \\its definition: `signed_in`, `role:<name>`, `person:<user id>`). A record or a file
    \\may have rows of its own instead: who (`anyone`, `signed_in`, a role, a person) and a
    \\status. A record with rows is open by those alone; with none, by its type's default.
    \\Only a live status opens anything: core's are `scheduled`, `active` (live),
    \\`suspended`, `expired` and `revoked`, and plugins add their own. Reads never look at
    \\a clock: a drip is a `scheduled` row and a job queued to make it `active`; a pause is
    \\`active` to `suspended`. Staff whose roles reach a type read its records whatever
    \\access says. Every change is an event under its operation's name.
    ,
};

pub const Give = struct {
    pub const name = "access.give";
    pub const description = "Open a record or a file to someone, now or scheduled";
    pub const details =
        \\Writes a row opening `record` to `who` with `status` (`active` unless said); a
        \\row for the same record and who has its status set instead. From then on the
        \\record is open by its own rows alone, not its type's default. Callers whose roles
        \\reach the record's type; a plugin, for the types its `access.write` names. Fails
        \\as not found for a record the caller cannot reach, as invalid for a bad who, and
        \\as `UnknownStatus` for a status no one declared.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unknown_status};
    pub const In = struct {
        record: []const u8,
        who: []const u8,
        status: []const u8 = "active",
    };
    pub const Out = struct {
        access: Row,
    };
    pub const example: In = .{
        .record = "a1b2c3d4e5f60718293a4b5c",
        .who = "role:courses.yoga",
        .status = "scheduled",
    };
    pub const example_out: Out = .{
        .access = example_row,
    };
    pub const field_docs: operation.Docs(In) = .{
        .record = "The record or file",
        .who = "`anyone`, `signed_in`, `role:<name>` or `person:<user id>`",
        .status = "Its status: `active` by default, `scheduled` for later",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .access = "id, record, who, status, live, created_at, updated_at",
    };
};

pub const Transition = struct {
    pub const name = "access.transition";
    pub const description = "Move a row to another status: open it, pause it, end it";
    pub const details =
        \\Moves the row `id` to `to` along a transition core or a plugin declares
        \\(`scheduled` to `active`, `active` to `suspended`, any to `revoked`...). What a
        \\queued job calls on a drip day or at a subscription's end. Fails as not found for
        \\a row the caller cannot reach, as `UnknownStatus` for an unknown `to`, and as
        \\`NotAMove` when no transition leads there.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{ unknown_status, not_a_move };
    pub const In = struct {
        id: []const u8,
        to: []const u8,
    };
    pub const Out = Give.Out;
    pub const example: In = .{
        .id = "0000019a1b2c3d4e5f607182",
        .to = "active",
    };
    pub const example_out: Out = .{
        .access = .{
            .id = example_row.id,
            .record = example_row.record,
            .who = example_row.who,
            .status = "active",
            .live = true,
            .created_at = example_row.created_at,
            .updated_at = example_row.updated_at,
        },
    };
    pub const field_docs: operation.Docs(In) = .{
        .id = "The row's id",
        .to = "The status to move it to",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .access = "The row as it is now",
    };
};

pub const Remove = struct {
    pub const name = "access.remove";
    pub const description = "Take one row away";
    pub const details =
        \\Deletes the row `id`. A record left with no rows follows its type's default
        \\again; to close a record to someone and keep it closed, move their row to
        \\`revoked` instead. Fails as not found for a row the caller cannot reach.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        id: []const u8,
    };
    pub const Out = struct {
        removed: []const u8,
        record: []const u8,
    };
    pub const example: In = .{
        .id = "0000019a1b2c3d4e5f607182",
    };
    pub const example_out: Out = .{
        .removed = "0000019a1b2c3d4e5f607182",
        .record = "a1b2c3d4e5f60718293a4b5c",
    };
    pub const field_docs: operation.Docs(In) = .{
        .id = "The row's id",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .removed = "The row's id",
        .record = "The record it opened",
    };
};

pub const Reset = struct {
    pub const name = "access.reset";
    pub const description = "Put a record or a file back on its type's default";
    pub const details =
        \\Deletes every row of `record`: it is open as its type's default says. Fails as
        \\not found for a record the caller cannot reach.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        record: []const u8,
    };
    pub const Out = struct {
        removed: u32,
    };
    pub const example: In = .{
        .record = "a1b2c3d4e5f60718293a4b5c",
    };
    pub const example_out: Out = .{
        .removed = 2,
    };
    pub const field_docs: operation.Docs(In) = .{
        .record = "The record or file",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .removed = "How many rows went",
    };
};

pub const List = struct {
    pub const name = "access.list";
    pub const description = "The rows of a record or a file, and whether it follows its type";
    pub const details =
        \\Every row of `record`, oldest first. `same_as_type` is true when it has none and
        \\its type's default decides: `type_default` lists that default (`anyone` for a
        \\Public type). Fails as not found for a record the caller cannot reach.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        record: []const u8,
    };
    pub const Out = struct {
        access: []const Row,
        same_as_type: bool,
        type_default: []const []const u8,
    };
    pub const example: In = .{
        .record = "a1b2c3d4e5f60718293a4b5c",
    };
    pub const example_out: Out = .{
        .access = &.{example_row},
        .same_as_type = false,
        .type_default = &.{"anyone"},
    };
    pub const field_docs: operation.Docs(In) = .{
        .record = "The record or file",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .access = "Its rows: id, record, who, status, live, created_at, updated_at",
        .same_as_type = "It has no rows: its type's default decides",
        .type_default = "Who its type's default opens it to",
    };
};

pub const Statuses = struct {
    pub const name = "access.statuses";
    pub const description = "The statuses access rows take and the moves between them";
    pub const details =
        \\Core's statuses (`scheduled`, `active`, `suspended`, `expired`, `revoked`) and
        \\each plugin's, with whether it opens anything (`live`), and every transition.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        statuses: []const Status,
        transitions: []const Move,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .statuses = &.{.{
            .id = "active",
            .label = "Active",
            .live = true,
        }},
        .transitions = &.{.{
            .from = "scheduled",
            .to = "active",
            .label = "Open now",
        }},
    };
    pub const output_docs: operation.Docs(Out) = .{
        .statuses = "id, label, live, owner",
        .transitions = "from, to, label",
    };
};

/// Who may enter this copy of the site at all.
pub const SiteAccess = struct {
    /// `open`, `signed_in` (anyone signed in), `staff` (only those who reach the admin),
    /// `roles` (the roles listed, and staff).
    mode: []const u8,
    roles: []const []const u8 = &.{},
};

pub const Site = struct {
    pub const name = "access.site";
    pub const description = "Who may enter this copy of the site at all";
    pub const details =
        \\This environment's own setting, never carried by a merge: `open`, `signed_in`,
        \\`staff` or `roles`. Checked before any page, island or file goes out, besides
        \\each record's access; while not `open` every answer is private and nothing
        \\reaches a shared cache.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = SiteAccess;
    pub const example: In = .{};
    pub const example_out: Out = .{
        .mode = "staff",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .mode = "`open`, `signed_in`, `staff` or `roles`",
        .roles = "For `roles`: the roles let in, staff always",
    };
};

pub const SetSite = struct {
    pub const name = "access.set_site";
    pub const description = "Set who may enter this copy of the site at all";
    pub const details =
        \\Administrators only. A staging copy can be `staff` while production stays
        \\`open`. Fails as invalid for an unknown mode or a bad role name.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = SiteAccess;
    pub const Out = SiteAccess;
    pub const example: In = .{
        .mode = "roles",
        .roles = &.{"tester"},
    };
    pub const example_out: Out = .{
        .mode = "roles",
        .roles = &.{"tester"},
    };
    pub const field_docs: operation.Docs(In) = .{
        .mode = "`open`, `signed_in`, `staff` or `roles`",
        .roles = "For `roles`: the roles let in",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .mode = "As set",
        .roles = "As set",
    };
};

pub const RuleChanged = struct {
    pub const name = "access.rule_changed";
    pub const description = "Say a static access rule's answers changed";
    pub const details =
        \\A static rule (`.access_rules`, `.kind = .static`) is asked once per record and its
        \\answers kept: built pages show what it opened. When what it decides on changes (a
        \\webhook from an outside service, a job, a write of the plugin's own), its plugin
        \\calls this: the kept answers go, the rule is asked again on the next read, and
        \\every page and static island that read a record the rule opens is drawn again.
        \\A plugin calls it for its own rules without asking; staff with `access.*` for any.
        \\Fails as not found for a rule no plugin declares.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        rule: []const u8,
    };
    pub const Out = struct {
        forgotten: u32,
    };
    pub const example: In = .{
        .rule = "restock.in_stock",
    };
    pub const example_out: Out = .{
        .forgotten = 12,
    };
    pub const field_docs: operation.Docs(In) = .{
        .rule = "The rule, `<plugin>.<rule>`",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .forgotten = "How many kept answers went",
    };
};

pub const Asked = @import("../model/access.zig").Asked;
pub const Keys = @import("../model/access.zig").Keys;
pub const Opened = @import("../model/access.zig").Opened;
pub const RuleKind = @import("../model/access.zig").RuleKind;
