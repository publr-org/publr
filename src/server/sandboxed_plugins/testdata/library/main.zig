//! Library
//!
//! How a library lends, kept both ways a plugin keeps settings: how it lends in a settings
//! record (`library.rules`), its reading room in an internal record (`library.room`). Each has
//! a form page, saved whole, and first questions that ask only some of it.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "library",
    .version = "0.1.0",
};

/// Book
///
/// What the library lends.
pub const Book = struct {
    /// Title
    title: []const u8,
};

pub const Books = publr.record.define(Book, .{
    .name = "library.book",
    .title_field = .title,
});

pub const Holiday = struct {
    /// Name
    name: []const u8 = "",
    /// Days
    days: i64 = 1,
};

pub const Visit = struct {
    /// Who came
    name: []const u8 = "",
    /// When
    at: ?publr.Time = null,
};

pub const Fee = struct {
    /// Paid in
    currency: []const u8 = "",
    /// Rate
    rate: publr.Decimal(8) = .{
        .units = 0,
    },
};

pub const Address = struct {
    /// Street
    street: []const u8 = "",
    /// Floor
    floor: i64 = 0,
};

/// Rules
///
/// How the library lends, with every kind of value settings can hold.
pub const Rules = struct {
    /// Days a loan lasts
    days: i64 = 14,
    /// Words on the slip
    slip: []const u8 = "",
    /// Holidays
    holidays: []const Holiday = &.{},
    /// Fees paid in other currencies
    fees: []const Fee = &.{},
    /// Visits
    visits: []const Visit = &.{},
    /// Words over the door
    words: []const []const u8 = &.{},
    /// Address
    address: Address = .{},
    /// Counted at
    counted: ?publr.Time = null,
    /// Deposit
    deposit: ?publr.Money = null,
    /// Fine a day
    fine: ?publr.Decimal(2) = null,
    /// Book of the month
    book: ?Books.Ref = null,
    /// Seats kept free
    free: ?i64 = null,
};

pub const Lending = publr.record.define(Rules, .{
    .name = "library.rules",
    .kind = .settings,
    .menu = .none,
});

/// Room
///
/// The reading room's own rules.
pub const Room = struct {
    /// Days a book stays in the room
    days: i64 = 14,
    /// Words on its door
    words: []const []const u8 = &.{},
    /// Opened at
    opened: publr.Time = .{
        .ms = 0,
    },
    /// Entry
    entry: publr.Money = .{},
};

pub const Rooms = publr.record.define(Room, .{
    .name = "library.room",
    .internal = true,
});

pub const Nothing = struct {};

const lending_id = publr.query.prepare(
    \\*[_type == "library.rules"][0]._id
, .{});

const room_id = publr.query.prepare(
    \\*[_type == "library.room"][0]._id
, .{});

/// How the library lends
///
/// Example:
///   in: {}
///   out: { "days": 14 }
pub const ReadRules = publr.operation.define(Nothing, Rules, .{
    .name = "loans",
    .kind = .read,
    .run = read_rules,
});

fn read_rules(ctx: *publr.Ctx, _: Nothing) publr.Error!Rules {
    std.debug.assert(ctx.now().ms >= 0);

    const id = try lending_id.execute(ctx, ?[]const u8, .{}) orelse return .{};

    return (try Lending.get(ctx, id, .{})).value;
}

/// Says how the library lends
///
/// Example:
///   in: { "days": 21 }
///   out: { "days": 21 }
pub const SaveRules = publr.operation.define(Rules, Rules, .{
    .name = "save_loans",
    .kind = .write,
    .run = save_rules,
});

fn save_rules(ctx: *publr.Ctx, in: Rules) publr.Error!Rules {
    std.debug.assert(ctx.now().ms >= 0);

    if (try lending_id.execute(ctx, ?[]const u8, .{})) |id| {
        try Lending.save(ctx, try Lending.get(ctx, id, .{}), in);
    } else {
        _ = try Lending.create(ctx, in);
    }

    return in;
}

/// The reading room's rules
///
/// Example:
///   in: {}
///   out: { "days": 14 }
pub const ReadRoom = publr.operation.define(Nothing, Room, .{
    .name = "room",
    .kind = .read,
    .run = read_room,
});

fn read_room(ctx: *publr.Ctx, _: Nothing) publr.Error!Room {
    std.debug.assert(ctx.now().ms >= 0);

    const id = try room_id.execute(ctx, ?[]const u8, .{}) orelse return .{};

    return (try Rooms.get(ctx, id, .{})).value;
}

/// Says the reading room's rules
///
/// Example:
///   in: { "days": 21 }
///   out: { "days": 21 }
pub const SaveRoom = publr.operation.define(Room, Room, .{
    .name = "save_room",
    .kind = .write,
    .run = save_room,
});

fn save_room(ctx: *publr.Ctx, in: Room) publr.Error!Room {
    std.debug.assert(ctx.now().ms >= 0);

    if (try room_id.execute(ctx, ?[]const u8, .{})) |id| {
        try Rooms.save(ctx, try Rooms.get(ctx, id, .{}), in);
    } else {
        _ = try Rooms.create(ctx, in);
    }

    return in;
}

const pages = [_]publr.plugin.Page{
    .{
        .path = "loans",
        .label = "Loans",
        .icon = "settings",
        .form = .{
            .read = ReadRules,
            .save = SaveRules,
        },
    },
    .{
        .path = "room",
        .label = "Reading room",
        .icon = "settings",
        .form = .{
            .read = ReadRoom,
            .save = SaveRoom,
        },
    },
};

const steps = [_]publr.plugin.Step{
    .{
        .title = publr.t("How long does a loan last?"),
        .read = ReadRules,
        .save = SaveRules,
        .fields = &.{ "days", "holidays" },
    },
    .{
        .title = publr.t("What does the slip say?"),
        .read = ReadRules,
        .save = SaveRules,
        .fields = &.{"slip"},
    },
    .{
        .title = publr.t("How long does a book stay in the room?"),
        .read = ReadRoom,
        .save = SaveRoom,
        .fields = &.{"days"},
    },
};

pub const plugin = publr.plugin.define(manifest, .{
    .records = &.{ Books, Lending, Rooms },
    .operations = &.{ ReadRules, SaveRules, ReadRoom, SaveRoom },
    .pages = &pages,
    .onboarding = &steps,
});
