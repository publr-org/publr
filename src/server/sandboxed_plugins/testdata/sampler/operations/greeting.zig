//! The words the sampler greets with: Settings › Greeting reads and saves them through these
//! two, and its Set up question asks them once, when the sampler is first enabled.
const publr = @import("publr");
const std = @import("std");

const Greetings = @import("../records/greeting.zig");

const kept_name = "site";
const words_default = "Hello";
const words_len_max: u32 = 200;

pub const ReadIn = struct {};

pub const Out = struct {
    /// What the sampler greets with
    words: []const u8,
};

/// The words the sampler greets with, as Settings › Greeting shows them
///
/// Example:
///   in: {}
///   out: { "words": "Hello" }
pub const Read = publr.operation.define(ReadIn, Out, .{
    .name = "greeting",
    .kind = .read,
    .run = read,
});

fn read(ctx: *publr.Ctx, _: ReadIn) publr.Error!Out {
    const kept = try Greetings.record.find_one(ctx, .name, kept_name) orelse {
        return .{
            .words = words_default,
        };
    };

    std.debug.assert(kept.value.words.len > 0);
    std.debug.assert(kept.value.words.len <= words_len_max);

    return .{
        .words = kept.value.words,
    };
}

pub const SaveIn = struct {
    /// What the sampler greets with
    words: []const u8,
};

/// Says what the sampler greets with
///
/// Example:
///   in: { "words": "Welcome" }
///   out: { "words": "Welcome" }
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
        });
    } else {
        _ = try Greetings.record.create(ctx, .{
            .name = kept_name,
            .words = in.words,
        });
    }

    return .{
        .words = in.words,
    };
}

/// Settings › Greeting: the one field, read and saved by the two above.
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
