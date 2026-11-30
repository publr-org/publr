const publr = @import("publr");

/// Sample note
///
/// A note the sampler keeps.
pub const SampleNote = struct {
    /// Note
    note: []const u8,
    /// Remind me at
    remind_at: ?publr.Time = null,
};

pub const record = publr.record.define(SampleNote, .{
    .name = "sampler.sample_note",
    .title_field = .note,
    .fields = .{
        .note = .{
            .validation = .{
                .required = true,
            },
            // The sampler's own dimension's field option: a note of its own in print.
            .sampler_printed = .own,
        },
    },
    .menu = .{
        .parent = &.{"sampler.notes"},
    },
    .taxonomies = &.{ "sampler.shelf", "sampler.flag" },
    .data_view = .{
        .columns = &.{.note},
    },
});
