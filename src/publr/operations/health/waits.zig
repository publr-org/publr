//! Site Health's section on pages waiting on outside servers: a page the server drew for a
//! request while a plugin's call to another server made it wait. The page still waited and
//! worked; what waited belongs in an island, a build or the queue, or is kept as it is when
//! the wait is needed there.
const operation = @import("../../operation.zig");

/// A case not seen for this long closes by itself: a week.
pub const open_ms: i64 = 7 * 24 * 60 * 60 * 1000;

pub const Wait = struct {
    /// The app the page belongs to.
    app: []const u8,
    /// The page's file in the app: `content/account/deals.publr`.
    page: []const u8,
    /// The plugin whose call went out.
    plugin: []const u8,
    /// Its operation that called out (`crm.vip`); empty when none ran.
    operation: []const u8,
    /// How often the page waited on it.
    times: u32,
    /// The longest wait, in milliseconds.
    longest_ms: u32,
    /// When it last happened, ms since the epoch.
    last_at: i64,
    /// Kept as it is: it no longer counts as a problem.
    kept: bool,
};

pub const Waits = struct {
    pub const name = "health.waits";
    pub const description = "List the pages that waited on an outside server while drawn";
    pub const details =
        \\Administrators only. A page the server draws for a request never should wait on
        \\another server; when a plugin's call made one wait, it is a case: one per page,
        \\plugin and operation, with how often and the longest wait. It still worked: move
        \\what called out into an island, a build or the queue, or keep it as it is with
        \\`health keep_wait` when the wait is needed there. A case not seen for a week
        \\closes by itself; kept ones stay listed. `open` counts the ones not kept.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        waits: []const Wait,
        open: u32,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .waits = &.{},
        .open = 0,
    };
    pub const output_docs: operation.Docs(Out) = .{
        .waits = "Each case: `app`, `page`, `plugin`, `operation`, `times`, `longest_ms`, " ++
            "`last_at`, `kept`; open ones first, at most 200",
        .open = "How many are not kept as they are",
    };
};

pub const KeepWait = struct {
    pub const name = "health.keep_wait";
    pub const description = "Keep a page's wait on an outside server as it is, or undo that";
    pub const details =
        \\Administrators only. For a wait that is needed where it is: the case stays
        \\listed as kept and no longer counts, nor shows on the page under `--dev`.
        \\`kept: false` makes it count again. Not found when no such case was noted.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        app: []const u8,
        page: []const u8,
        plugin: []const u8,
        operation: []const u8 = "",
        kept: bool = true,
    };
    pub const Out = struct {
        kept: bool,
    };
    pub const example: In = .{
        .app = "www",
        .page = "content/account/deals.publr",
        .plugin = "crm",
        .operation = "crm.vip",
    };
    pub const example_out: Out = .{
        .kept = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .app = "The app the page belongs to",
        .page = "The page's file in the app, as `health waits` names it",
        .plugin = "The plugin whose call went out",
        .operation = "Its operation that called out, as `health waits` names it",
        .kept = "False to make it count again",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .kept = "Whether it is kept as it is now",
    };
};
