//! `ctx.work()`: a plugin's background work, reported as it goes, and `ctx.notify()`: telling
//! the people in the admin something. Both show under the admin's bell, compiled in or
//! installed alike. A run is the plugin's own: core sets the plugin and whom it is shown to
//! (the person whose call started it; the administrators when nobody did).
//!
//! ```zig
//! // An operation a person runs (Import): the run, and the first batch queued.
//! const run = try ctx.work().start(.{ .label = "Importing products", .total = 4300 });
//! try ctx.queue(ImportBatch, .{ .run = run, .from = 0 }, .{});
//!
//! // ImportBatch: 200 at a time, the same run stepped by each.
//! try ctx.work().step(in.run, in.from + 200, 0);
//! if (more) try ctx.queue(ImportBatch, .{ .run = in.run, .from = in.from + 200 }, .{})
//! else try ctx.work().finish(in.run, .done);
//!
//! // A message, in the write of what it tells of.
//! try ctx.notify(.{
//!     .title = "3 orders wait for shipping",
//!     .link = "/admin/orders",
//!     .role = "shop_staff",
//! });
//! ```
//!
//! A job declared with `.work = "Syncing stock"` is reported without code: core starts its
//! run when it is queued (or when a repeating one runs), ends it done when the job ran and
//! failed, with the reason, when it failed for good; `ctx.work().current()` is its id, to
//! step it.
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const operations = @import("operations/work.zig");
const notification = @import("operations/notification.zig");

pub const Error = @import("operation.zig").Error;

/// A run begun.
pub const Started = struct {
    /// What it does, as people read it, up to 120 characters: `Importing products`.
    label: []const u8,
    /// What started it, up to 200 characters: `products.csv uploaded`.
    cause: []const u8 = "",
    /// How many items it has; 0 when not known yet.
    total: u32 = 0,
};

/// How a run ended: `done`, or `failed` when it stopped short of its items. One whose items
/// failed ends as failed either way.
pub const Ended = enum { done, failed };

/// A message under the bell: for one person (`person`, an account's id), everyone holding a
/// role (`role`), or everyone in the admin (neither).
pub const Notification = struct {
    /// What it says, up to 120 characters.
    title: []const u8,
    /// More, up to 500 characters.
    text: []const u8 = "",
    /// Where it leads: a path on the site (`/admin/...`) or an https address.
    link: []const u8 = "",
    person: []const u8 = "",
    role: []const u8 = "",
};

/// The plugin's runs of background work: `ctx.work()`.
pub const Work = struct {
    ctx: *Ctx,

    /// A run begun; its id is what its steps and its end name, and what a job queued for it
    /// carries in its input.
    pub fn start(self: Work, run: Started) Error!i64 {
        std.debug.assert(run.label.len > 0);

        const started = try self.ctx.call(operations.Start, .{
            .label = run.label,
            .cause = run.cause,
            .total = run.total,
        });

        std.debug.assert(started.id > 0);

        return started.id;
    }

    /// `done` items of `total` so far (a `total` of 0 keeps the one it had).
    pub fn step(self: Work, id: i64, done: u32, total: u32) Error!void {
        std.debug.assert(id > 0);

        _ = try self.ctx.call(operations.Step, .{
            .id = id,
            .done = done,
            .total = total,
        });
    }

    /// One item failed, and why: the run goes on, and ends as failed.
    pub fn fail(self: Work, id: i64, item: []const u8, reason: []const u8) Error!void {
        std.debug.assert(id > 0);
        std.debug.assert(item.len > 0);

        _ = try self.ctx.call(operations.Fail, .{
            .id = id,
            .item = item,
            .reason = reason,
        });
    }

    /// The run ended.
    pub fn finish(self: Work, id: i64, ended: Ended) Error!void {
        std.debug.assert(id > 0);

        _ = try self.ctx.call(operations.Finish, .{
            .id = id,
            .stopped = ended == .failed,
        });
    }

    /// In a job declared with `.work`, the run core started for it; 0 anywhere else.
    pub fn current(self: Work) Error!i64 {
        const found = try self.ctx.call(operations.Current, .{});

        std.debug.assert(found.id >= 0);

        return found.id;
    }
};

/// `ctx.notify(.{ .title, .text, .link, .person | .role })`.
pub fn notify(ctx: *Ctx, said: Notification) Error!void {
    std.debug.assert(said.title.len > 0);

    _ = try ctx.call(notification.Send, .{
        .title = said.title,
        .text = said.text,
        .link = said.link,
        .person = said.person,
        .role = said.role,
    });
}
