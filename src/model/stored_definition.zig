//! A definition as it is stored: keys added since the previous minor release are left out
//! while they hold their defaults, so that release can still read the database after a
//! step back (`.agents/specs/updates.md`: a minor's database runs the minor before it).
//! A key comes off this list once the release before has it. A key no definition has any more
//! is left out as one is read: what sites hold, and what a branch or a pack carries, was
//! written with it. Any other key a definition does not have is refused, so nothing a newer
//! release wrote is dropped unseen.

const std = @import("std");

/// Keys added in 0.10.0 at their defaults, as `std.json` writes them: a type's or a
/// taxonomy's own, then a field's at any depth. None is ever an object's first key, so each
/// follows a comma; inside a JSON string its quotes would be escaped, so a match is a key.
pub const at_defaults = [_][]const u8{
    ",\"vault\":null",
    ",\"vault_rule\":\"\"",
    ",\"vault_choices\":[]",
    ",\"access\":[]",
    ",\"sign_in_message\":\"\"",
    ",\"access_message\":\"\"",
    ",\"read_only\":false",
    ",\"encrypted\":false",
    ",\"lookup\":false",
};

/// A type's own key before 0.12.0: where its records lived, now the templates' alone to say.
const removed = "url";

/// `text`, a stored definition, without the definition's own `removed` key, as `std.json`
/// writes it: a string value. A field's `url` (its rules, a link's part) stays.
pub fn leave_out_removed(
    arena: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(text.len > 0);

    const written = ",\"" ++ removed ++ "\":\"";
    var depth: u32 = 0;
    var in_string = false;
    var at: usize = 0;

    while (at < text.len) : (at += 1) {
        const byte = text[at];

        if (in_string) {
            if (byte == '\\') {
                at += 1;
            } else if (byte == '"') {
                in_string = false;
            }

            continue;
        }

        switch (byte) {
            '"' => in_string = true,
            '{', '[' => depth += 1,
            '}', ']' => depth -|= 1,
            ',' => if (depth == 1 and std.mem.startsWith(u8, text[at..], written)) {
                const value = at + written.len;
                const end = std.mem.indexOfScalarPos(u8, text, value, '"') orelse return text;

                return std.mem.concat(arena, u8, &.{ text[0..at], text[end + 1 ..] });
            },
            else => {},
        }
    }

    return text;
}

test "a stored definition's `url` is left out, a field's kept, any other unknown key left in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rest = ",\"fields\":[{\"name\":\"site\",\"validation\":{\"min\":1,\"url\":{}}," ++
        "\"default\":{\"text\":\"a\",\"url\":\"posts\"}}]}";
    const before = "{\"handle\":\"post\",\"description\":\"a \\\",\\\"url\\\":\\\"b\\\" c\"";

    for ([_][]const u8{ "", "blog/posts" }) |url| {
        const stored = try std.mem.concat(arena, u8, &.{
            before, ",\"url\":\"", url, "\",\"public\":true", rest,
        });

        try std.testing.expectEqualStrings(
            before ++ ",\"public\":true" ++ rest,
            try leave_out_removed(arena, stored),
        );
    }

    const written = before ++ rest;

    try std.testing.expectEqualStrings(written, try leave_out_removed(arena, written));
}

/// `encoded` (a definition's JSON, as `std.json` writes it) with the listed keys at their
/// defaults left out, in place: the result is a prefix of `encoded`'s own bytes.
pub fn leave_out_defaults(encoded: []u8) []u8 {
    std.debug.assert(encoded.len > 0);

    var kept: usize = 0;
    var at: usize = 0;

    scan: while (at < encoded.len) {
        if (encoded[at] == ',') {
            inline for (at_defaults) |default| {
                if (std.mem.startsWith(u8, encoded[at..], default)) {
                    at += default.len;
                    continue :scan;
                }
            }
        }

        encoded[kept] = encoded[at];
        kept += 1;
        at += 1;
    }

    std.debug.assert(kept <= encoded.len);

    return encoded[0..kept];
}

test "keys newer than the release before are left out at their defaults, set ones kept" {
    var given = ("{\"handle\":\"post\",\"vault\":null,\"access\":[]," ++
        "\"sign_in_message\":\"Members only\"," ++
        "\"description\":\"a ,\\\"access\\\":[] in words\"," ++
        "\"fields\":[{\"name\":\"price\",\"read_only\":false,\"encrypted\":true," ++
        "\"fields\":[{\"name\":\"inner\",\"lookup\":false}]}]}").*;

    try std.testing.expectEqualStrings("{\"handle\":\"post\",\"sign_in_message\":" ++
        "\"Members only\",\"description\":\"a ,\\\"access\\\":[] in words\"," ++
        "\"fields\":[{\"name\":\"price\",\"encrypted\":true," ++
        "\"fields\":[{\"name\":\"inner\"}]}]}", leave_out_defaults(&given));
}
