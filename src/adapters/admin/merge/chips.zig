//! A copy of the site as the branch switcher draws it: its name, the tone and icon of its
//! kind (the live site green with a rocket, a staging or development environment blue or
//! violet, a branch amber), and a solid stripe for the live site, hatched for the rest.
const std = @import("std");
const remotes = @import("../../../operations/branch.zig");

const Entry = remotes.Entry;

const Look = struct {
    tone: []const u8,
    icon: []const u8,
};

fn look_of(entry: Entry) Look {
    std.debug.assert(entry.name.len > 0);

    if (entry.live) return .{
        .tone = "success",
        .icon = "rocket",
    };

    if (entry.kind == .branch) return .{
        .tone = "warning",
        .icon = "branch",
    };

    return switch (entry.role) {
        .staging => .{
            .tone = "info",
            .icon = "environment",
        },
        .development => .{
            .tone = "review",
            .icon = "environment",
        },
        .none => .{
            .tone = "info",
            .icon = "environment",
        },
    };
}

/// The page's `from_*` fields made the branch's chip and its `into_*` fields the chip of the
/// copy it merges into.
pub fn fill(comptime Props: type, props: *Props, from: Entry, into: Entry) void {
    std.debug.assert(from.name.len > 0 and into.name.len > 0);

    const from_look = look_of(from);
    const into_look = look_of(into);

    props.from_label = from.title;
    props.from_tone = std.meta.stringToEnum(@FieldType(Props, "from_tone"), from_look.tone).?;
    props.from_icon = std.meta.stringToEnum(@FieldType(Props, "from_icon"), from_look.icon).?;
    props.from_live = from.live;
    props.into_label = into.title;
    props.into_tone = std.meta.stringToEnum(@FieldType(Props, "into_tone"), into_look.tone).?;
    props.into_icon = std.meta.stringToEnum(@FieldType(Props, "into_icon"), into_look.icon).?;
    props.into_live = into.live;

    if (@hasField(Props, "from_href")) {
        props.from_href = from.address;
    }
}
