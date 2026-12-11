//! A definition as it is stored: keys added since the previous minor release are left out
//! while they hold their defaults, so that release can still read the database after a
//! step back (`.agents/specs/updates.md`: a minor's database runs the minor before it).
//! A key comes off this list once the release before has it.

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
