//! The Set up flow's two calls besides the plugins' own: a session saying its work is done,
//! so the onboarding steps of the plugins it enabled open (`plugin.setup_ready`, which
//! `publr done` calls), and what the site built anew since a step's answer was saved, so
//! the preview beside the flow shows where the answer surfaces (`plugin.setup_changed`).
const operation = @import("../../operation.zig");

/// Pages a `plugin.setup_changed` answer names, at most.
pub const pages_max: u32 = 20;

pub const SetupReady = struct {
    pub const name = "plugin.setup_ready";
    pub const description = "Say the work is done: plugins enabled meanwhile ask their setup now";
    pub const details =
        \\Administrators only. Plugins enabled by an agent or a command keep their onboarding
        \\steps waiting while the work goes on; this says it is done, so the next admin page
        \\(or a branch's review) opens the Set up flow with every step waiting. `publr done`
        \\calls it. Answers `waiting` true when any step waits.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {};
    pub const Out = struct {
        waiting: bool,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .waiting = true,
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .waiting = "Steps wait: the Set up flow opens on the next admin page",
    };
};

pub const SetupChanged = struct {
    pub const name = "plugin.setup_changed";
    pub const description = "The site's pages built anew since a revision";
    pub const details =
        \\Administrators only. The addresses of the site's pages whose built bytes changed
        \\after `since`, the published log's revision, newest last, and the revision now:
        \\without `since`, the revision alone. The Set up flow's preview follows them to
        \\where a step's answer shows. `reset` when the log no longer reaches so far back.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        since: ?u64 = null,
    };
    pub const Out = struct {
        revision: u64,
        reset: bool,
        pages: []const []const u8,
    };
    pub const example: In = .{
        .since = 41,
    };
    pub const example_out: Out = .{
        .revision = 42,
        .reset = false,
        .pages = &.{"/products/mug"},
    };
    pub const field_docs: operation.Docs(In) = .{
        .since = "The revision the last answer named; none for the revision now",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .revision = "The revision now: ask again from here",
        .reset = "The log does not reach back to `since`: anything may have changed",
        .pages = "Each page's address on the site",
    };
};
