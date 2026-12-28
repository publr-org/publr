const publr = @import("publr");

/// The words the sampler greets with, kept once under `name`.
pub const Greeting = struct {
    name: []const u8,
    words: []const u8,
    times: u8 = 1,
    pace: publr.Decimal(1) = .{
        .units = 10,
    },
};

pub const record = publr.record.define(Greeting, .{
    .name = "sampler.greeting",
    .internal = true,
    .indexed = &.{.name},
});
