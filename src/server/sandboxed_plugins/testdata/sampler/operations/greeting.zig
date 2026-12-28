//! The words the sampler greets with: Settings › Greeting reads and saves them through these
//! two, and its Set up question asks them once, when the sampler is first enabled.
const publr = @import("publr");
const std = @import("std");

const Greetings = @import("../records/greeting.zig");

const kept_name = "site";
const words_default = "Hello";
const words_len_max: u32 = 200;
const times_default: u8 = 1;
/// Seconds between two greetings, to a tenth.
const Pace = publr.Decimal(1);
const pace_default: Pace = .{
    .units = 10,
};

pub const ReadIn = struct {};

pub const Out = struct {
    /// What the sampler greets with
    words: []const u8,
    /// How many times it says them
    times: u8,
    /// Seconds between two greetings
    pace: Pace,
};

/// The words the sampler greets with, as Settings › Greeting shows them
///
/// Example:
///   in: {}
///   out: { "words": "Hello", "times": 1, "pace": "1.0" }
pub const Read = publr.operation.define(ReadIn, Out, .{
    .name = "greeting",
    .kind = .read,
    .run = read,
});

fn read(ctx: *publr.Ctx, _: ReadIn) publr.Error!Out {
    const kept = try Greetings.record.find_one(ctx, .name, kept_name) orelse {
        return .{
            .words = words_default,
            .times = times_default,
            .pace = pace_default,
        };
    };

    std.debug.assert(kept.value.words.len > 0);
    std.debug.assert(kept.value.words.len <= words_len_max);

    return .{
        .words = kept.value.words,
        .times = kept.value.times,
        .pace = kept.value.pace,
    };
}

pub const SaveIn = struct {
    /// What the sampler greets with
    words: []const u8,
    /// How many times it says them
    times: u8 = times_default,
    /// Seconds between two greetings
    pace: Pace = pace_default,
};

/// Says what the sampler greets with
///
/// Example:
///   in: { "words": "Welcome", "times": 2, "pace": "0.5" }
///   out: { "words": "Welcome", "times": 2, "pace": "0.5" }
pub const Save = publr.operation.define(SaveIn, Out, .{
    .name = "save_greeting",
    .kind = .write,
    .validate = check,
    .run = save,
});

fn check(in: SaveIn, problems: *publr.Problems(SaveIn)) void {
    if (in.words.len == 0 or in.words.len > words_len_max) {
        problems.add(.words, "1 to 200 characters");
    }
}

fn save(ctx: *publr.Ctx, in: SaveIn) publr.Error!Out {
    std.debug.assert(in.words.len > 0);
    std.debug.assert(in.words.len <= words_len_max);

    if (try Greetings.record.find_one(ctx, .name, kept_name)) |kept| {
        try Greetings.record.save(ctx, kept, .{
            .words = in.words,
            .times = in.times,
            .pace = in.pace,
        });
    } else {
        _ = try Greetings.record.create(ctx, .{
            .name = kept_name,
            .words = in.words,
            .times = in.times,
            .pace = in.pace,
        });
    }

    return .{
        .words = in.words,
        .times = in.times,
        .pace = in.pace,
    };
}

/// Settings › Greeting: the three fields, read and saved by the two above.
pub const page = publr.plugin.Page{
    .path = "greeting",
    .label = "Greeting",
    .icon = "stack",
    .form = .{
        .read = Read,
        .save = Save,
    },
};

/// Asked once, when the sampler is first enabled; skipped, it greets with "Hello".
pub const step = publr.plugin.Step{
    .title = "What should the sampler greet with?",
    .description = "Skipped, it says Hello.",
    .read = Read,
    .save = Save,
};
