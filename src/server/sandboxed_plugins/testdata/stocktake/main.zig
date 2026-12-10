//! Takes stock of the shelf when there is one.
//!
//! Works with `shelf` (`compatible_with`): counts through `shelf count`, restocks through
//! `shelf restock`, reads items' titles and its bins' counts, logs each `shelf.restocked`,
//! and works out a tally's `asked` through `shelf asker`. A remote that no longer fits is
//! off on its own (its call answers unavailable, its hook stays quiet) while the rest keeps
//! working.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "stocktake",
    .version = "0.1.0",
};

pub const ShelfCount = publr.remote.operation("shelf.count", struct {}, struct {
    count: u32,
});

pub const ShelfRestock = publr.remote.operation("shelf.restock", struct {
    sku: []const u8,
}, struct {
    told: bool,
});

/// A shelf item as stocktake reads it: only its title.
pub const ShelfItem = publr.remote.record("shelf.item", struct {
    title: []const u8,
});

/// A bin of shelf's own (an internal record), as stocktake reads it: its count.
pub const ShelfBin = publr.remote.record("shelf.bin", struct {
    count: u32,
});

pub const ShelfRestocked = publr.remote.event("shelf.restocked", struct {
    sku: []const u8,
});

pub const ShelfAsker = publr.remote.operation("shelf.asker", struct {}, struct {
    plugin: []const u8,
});

/// A tally of stocktake's own, with whom shelf saw asking when its `asked` was worked out.
pub const Tally = struct {
    /// What it is a tally of
    label: []const u8,
    /// Asked: worked out by `asking`, stored with the tally
    asked: Asked = .{},
};

pub const Asked = struct {
    /// The plugin shelf saw asking
    by: []const u8 = "",
};

pub const Tallies = publr.record.define(Tally, .{
    .name = "stocktake.tally",
    .internal = true,
    .fields = .{
        .asked = .{
            .kind = "virtual",
            .options = .{
                .virtual = .{
                    .computed = asking,
                },
            },
        },
    },
});

/// Asks shelf who is asking: stocktake's code, whoever wrote or read the tally.
fn asking(ctx: *publr.Ctx, tally: *const Tally) publr.Error!Asked {
    std.debug.assert(tally.label.len > 0);

    const answered = try ctx.call(ShelfAsker, .{});

    return .{
        .by = answered.plugin,
    };
}

pub const KeepIn = struct {
    /// What to keep a tally of
    label: []const u8,
};

pub const KeepOut = struct {
    /// The plugin shelf saw asking when the tally's `asked` was worked out
    asked_by: []const u8,
};

/// Keeps a tally, whose `asked` core works out through `shelf asker`, and reads it back.
///
/// Example:
///   in: { "label": "Aisle 3" }
///   out: { "asked_by": "stocktake" }
pub const Keep = publr.operation.define(KeepIn, KeepOut, .{
    .name = "keep",
    .kind = .write,
    .run = keep,
});

fn keep(ctx: *publr.Ctx, in: KeepIn) publr.Error!KeepOut {
    std.debug.assert(ctx.now().ms >= 0);

    if (in.label.len == 0 or in.label.len > 64) {
        return error.Invalid;
    }

    const id = try Tallies.create(ctx, .{
        .label = in.label,
    });
    const kept = try Tallies.get(ctx, id, .{});

    return .{
        .asked_by = kept.value.asked.by,
    };
}

pub const AskIn = struct {};

pub const AskOut = struct {
    /// The plugin shelf saw asking
    asked_by: []const u8,
};

/// Asks shelf who is asking, from stocktake's own operation: shelf sees stocktake.
///
/// Example:
///   in: {}
///   out: { "asked_by": "stocktake" }
pub const Ask = publr.operation.define(AskIn, AskOut, .{
    .name = "ask",
    .kind = .read,
    .run = ask,
});

fn ask(ctx: *publr.Ctx, _: AskIn) publr.Error!AskOut {
    std.debug.assert(ctx.now().ms >= 0);

    const answered = try ctx.call(ShelfAsker, .{});

    return .{
        .asked_by = answered.plugin,
    };
}

pub const AskLaterOut = struct {
    /// Whether the job was queued
    queued: bool,
};

/// Queues a job that asks shelf who is asking: shelf sees stocktake from a job too.
///
/// Example:
///   in: {}
///   out: { "queued": true }
pub const AskLater = publr.operation.define(AskIn, AskLaterOut, .{
    .name = "ask_later",
    .kind = .write,
    .run = ask_later,
});

fn ask_later(ctx: *publr.Ctx, in: AskIn) publr.Error!AskLaterOut {
    std.debug.assert(ctx.now().ms >= 0);

    try ctx.queue(Asking, in, .{});

    return .{
        .queued = true,
    };
}

/// Asks shelf who is asking and logs the answer: `Asked by stocktake`.
pub const Asking = publr.job.define(AskIn, .{
    .name = "asking",
    .run = asking_later,
});

fn asking_later(ctx: *publr.QueueCtx, _: AskIn) publr.Error!void {
    std.debug.assert(ctx.now().ms >= 0);

    const answered = try ctx.call(ShelfAsker, .{});

    ctx.log(.info, "Asked by {s}", .{answered.plugin});
}

pub const TakeIn = struct {};

pub const TakeOut = struct {
    /// How many items the shelf holds
    count: u32,
};

/// Counts the shelf through `shelf count`.
///
/// Example:
///   in: {}
///   out: { "count": 1 }
pub const Take = publr.operation.define(TakeIn, TakeOut, .{
    .name = "take",
    .kind = .read,
    .run = take,
});

fn take(ctx: *publr.Ctx, _: TakeIn) publr.Error!TakeOut {
    std.debug.assert(ctx.now().ms >= 0);

    const counted = try ctx.call(ShelfCount, .{});

    return .{
        .count = counted.count,
    };
}

pub const CountManyIn = struct {
    /// How many times to ask
    times: u32,
};

/// Counts the shelf through `shelf count` again and again, in one call: what nested calls
/// cost the call's memory.
///
/// Example:
///   in: { "times": 2 }
///   out: { "count": 0 }
pub const CountMany = publr.operation.define(CountManyIn, TakeOut, .{
    .name = "count_many",
    .kind = .read,
    .run = count_many,
});

fn count_many(ctx: *publr.Ctx, in: CountManyIn) publr.Error!TakeOut {
    std.debug.assert(in.times <= 10_000);

    var counted: u32 = 0;
    var asked: u32 = 0;

    while (asked < in.times) : (asked += 1) {
        counted = (try ctx.call(ShelfCount, .{})).count;
    }

    return .{
        .count = counted,
    };
}

pub const ReadManyIn = struct {
    /// The shelf item, by id
    item: []const u8,
    /// How many times to read it
    times: u32,
};

pub const ReadManyOut = struct {
    /// The item's title
    title: []const u8,
};

/// Reads a shelf item again and again, in one call: what calls to Publr's own operations
/// cost the call's memory.
///
/// Example:
///   in: { "item": "a1b2c3d4e5f60718293a4b5c", "times": 2 }
///   out: { "title": "Tea" }
pub const ReadMany = publr.operation.define(ReadManyIn, ReadManyOut, .{
    .name = "read_many",
    .kind = .read,
    .run = read_many,
});

fn read_many(ctx: *publr.Ctx, in: ReadManyIn) publr.Error!ReadManyOut {
    std.debug.assert(in.times > 0);
    std.debug.assert(in.times <= 10_000);

    var title: []const u8 = "";
    var read: u32 = 0;

    while (read < in.times) : (read += 1) {
        title = (try ShelfItem.get(ctx, in.item, .{})).value.title;
    }

    return .{
        .title = title,
    };
}

pub const PassOnIn = struct {
    /// The SKU back in stock
    sku: []const u8,
};

pub const PassOnOut = struct {
    /// Whether the shelf told
    told: bool,
};

/// Tells the shelf an item came back, through `shelf restock`.
///
/// Example:
///   in: { "sku": "A-1" }
///   out: { "told": true }
pub const PassOn = publr.operation.define(PassOnIn, PassOnOut, .{
    .name = "pass_on",
    .kind = .write,
    .run = pass_on,
});

fn pass_on(ctx: *publr.Ctx, in: PassOnIn) publr.Error!PassOnOut {
    std.debug.assert(in.sku.len > 0);

    const answered = try ctx.call(ShelfRestock, .{
        .sku = in.sku,
    });

    return .{
        .told = answered.told,
    };
}

pub const NoteIn = struct {
    /// What to note
    text: []const u8,
};

pub const NoteOut = struct {
    /// Whether it was noted
    noted: bool,
};

/// Notes something in its log: works whatever the shelf is.
///
/// Example:
///   in: { "text": "Aisle 3 done" }
///   out: { "noted": true }
pub const Note = publr.operation.define(NoteIn, NoteOut, .{
    .name = "note",
    .kind = .write,
    .run = note,
});

fn note(ctx: *publr.Ctx, in: NoteIn) publr.Error!NoteOut {
    std.debug.assert(ctx.now().ms >= 0);

    if (in.text.len == 0 or in.text.len > 200) {
        return error.Invalid;
    }

    ctx.log(.info, "Noted: {s}", .{in.text});

    return .{
        .noted = true,
    };
}

/// Said once stocktake heard an item is back: an event an `on` hook emits, outside any write.
pub const Noted = publr.event.define(.{
    .name = "noted",
    .payload = struct {
        /// The SKU back in stock
        sku: []const u8,
    },
});

/// Logs each SKU back in stock, and says it noted it (`stocktake.noted`).
fn heard(ctx: *publr.QueueCtx, payload: ShelfRestocked.Payload) publr.Error!void {
    std.debug.assert(payload.sku.len > 0);

    ctx.log(.info, "Back in stock: {s}", .{payload.sku});
    ctx.emit(Noted, .{
        .sku = payload.sku,
    });
}

/// Logs what it noted: heard from its own event, emitted by its other hook.
fn noted(ctx: *publr.QueueCtx, payload: Noted.Payload) publr.Error!void {
    std.debug.assert(payload.sku.len > 0);

    ctx.log(.info, "Noted: {s}", .{payload.sku});
}

pub const plugin = publr.plugin.define(manifest, .{
    .compatible_with = .{"shelf"},
    .remotes = &.{ ShelfCount, ShelfItem, ShelfRestocked, ShelfBin, ShelfRestock, ShelfAsker },
    .records = &.{Tallies},
    .operations = &.{ Take, CountMany, ReadMany, PassOn, Note, Keep, Ask, AskLater },
    .jobs = &.{Asking},
    .hooks = &.{
        publr.on(ShelfRestocked, heard),
        publr.on(Noted, noted),
    },
    .events = &.{Noted},
    .permissions = &.{
        .{
            .key = "records.read",
            .records = &.{"shelf.item"},
            .reason = "Reads each item's title when it takes stock",
        },
        .{
            .key = "call:shelf.count",
            .reason = "Counts the shelf",
        },
        .{
            .key = "call:shelf.restock",
            .reason = "Tells the shelf an item came back",
        },
        .{
            .key = "call:shelf.asker",
            .reason = "Asks the shelf who is asking, for each tally",
        },
    },
});
