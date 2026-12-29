//! What `--help` prints for an example's values, as a shell reads them.
const std = @import("std");
const help = @import("../help.zig");
const AnyRef = @import("../../publr/plugin/record_define.zig").AnyRef;

test "a record in an example is typed by its bare id, which the command takes" {
    const item: AnyRef = comptime .{
        .id = "a1b2c3d4e5f60718293a4b5c",
    };
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try help.print_example_value(item, &out);
    try std.testing.expectEqualStrings("a1b2c3d4e5f60718293a4b5c", out.buffered());
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '"') == null);
}
