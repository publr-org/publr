//! What a write holding an amount in a currency the site does not price in is told.
const std = @import("std");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
const registry = @import("../server/registry.zig");
const records = @import("../operations/record.zig");
const content_types = @import("../operations/content_type.zig");

test "an amount in a currency the site does not price in is refused, naming both" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    const definition =
        \\{"handle":"variant","name":"Variant","fields":[
        \\ {"name":"title","label":"Title","kind":"string"},
        \\ {"name":"price","label":"Price","kind":"money"}]}
    ;
    _ = try registry.SDK.dispatch(&system, content_types.Create, .{
        .definition = try model.content_type.read(system.arena, definition),
    });
    system.site_currencies = &.{.{
        .code = "USD",
    }};

    const refused = registry.SDK.dispatch(&system, records.Create, .{
        .type = "variant",
        .document = .example_of("{\"title\":\"1 kg\",\"price\":{\"PLN\":1299}}"),
    });

    try std.testing.expectError(error.Invalid, refused);
    try std.testing.expectEqual(@as(usize, 1), system.problems.len);
    try std.testing.expectEqualStrings("price", system.problems[0].field);
    try std.testing.expectEqualStrings(
        "PLN is not a currency this site prices in: it takes USD",
        system.problems[0].message,
    );
}
