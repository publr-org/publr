//! A script a plugin may put on the site's pages (`.site_scripts`): loaded from an address
//! (`src`) or written into the page from a file inside the plugin (`body`). It reaches a page
//! only when an administrator approved it as it is now: the approval keeps its fingerprint,
//! so a new version that changes the address or the file asks again.
const std = @import("std");

pub const scripts_max: u32 = 8;
pub const name_len_max: u32 = 32;
pub const reason_len_max: u32 = 200;
pub const src_len_max: u32 = 1024;
pub const body_bytes_max: u32 = 64 << 10;
/// Hex of a SHA-256.
pub const fingerprint_len: u32 = 64;

pub const SiteScript = struct {
    /// The plugin's own name for it (`pixel`, `banner`): lower-case letters, digits, `_`
    name: []const u8,
    /// What it does on the pages, for the administrator who approves it
    reason: []const u8,
    /// Where it loads from: an `https://` address; empty when it is a file
    src: []const u8 = "",
    /// The file's text, written into the page; empty when it loads from `src`
    body: []const u8 = "",
};

/// Why `script` cannot be declared, or null when it can.
pub fn problem(script: SiteScript) ?[]const u8 {
    if (!valid_name(script.name)) {
        return "a name of 1 to 32 lower-case letters, digits and `_`";
    }

    if (script.reason.len == 0 or script.reason.len > reason_len_max) {
        return "a `.reason` of 1 to 200 characters";
    }

    std.debug.assert(script.name.len > 0);

    const from_src = script.src.len > 0;

    if (from_src == (script.body.len > 0)) {
        return "either `.src` (an https address) or `.file` (the script's text), not both";
    }

    if (from_src) {
        const https = std.mem.startsWith(u8, script.src, "https://");

        if (!https or script.src.len > src_len_max or has_quote_or_space(script.src)) {
            return "a `.src` that is an https address of at most 1024 characters";
        }

        return null;
    }

    if (script.body.len > body_bytes_max) {
        return "a file of at most 64 KiB";
    }

    if (std.ascii.findIgnoreCasePosLinear(script.body, 0, "</script") != null) {
        return "a file that never writes `</script`";
    }

    return null;
}

fn valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > name_len_max) {
        return false;
    }

    std.debug.assert(name.len <= name_len_max);

    for (name) |char| {
        const fits = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_';

        if (!fits) {
            return false;
        }
    }

    return true;
}

fn has_quote_or_space(text: []const u8) bool {
    std.debug.assert(text.len <= src_len_max);

    for (text) |char| {
        if (char == '"' or char == '\'' or char == '<' or char == '>' or char <= ' ') {
            return true;
        }
    }

    return false;
}

/// What an approval holds: the SHA-256 of where it loads from, or of the file, in hex.
pub fn fingerprint(script: SiteScript) [fingerprint_len]u8 {
    std.debug.assert(script.src.len > 0 or script.body.len > 0);

    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});

    hasher.update(if (script.src.len > 0) "src:" else "body:");
    hasher.update(if (script.src.len > 0) script.src else script.body);
    hasher.final(&digest);

    return std.fmt.bytesToHex(digest, .lower);
}

test "a script loads from an https address or is a file, never writes </script>" {
    try std.testing.expectEqual(null, problem(.{
        .name = "pixel",
        .reason = "Counts visits",
        .src = "https://cdn.example.com/p.js",
    }));
    try std.testing.expectEqual(null, problem(.{
        .name = "banner",
        .reason = "Asks for consent",
        .body = "console.log(1)",
    }));
    try std.testing.expect(problem(.{
        .name = "pixel",
        .reason = "Counts visits",
        .src = "http://cdn.example.com/p.js",
    }) != null);
    try std.testing.expect(problem(.{
        .name = "pixel",
        .reason = "Counts visits",
        .src = "https://x.test/a\" onload=\"x",
    }) != null);
    try std.testing.expect(problem(.{
        .name = "banner",
        .reason = "Asks",
        .body = "a</SCRIPT><script>b",
    }) != null);
    try std.testing.expect(problem(.{
        .name = "Banner",
        .reason = "Asks",
        .body = "a",
    }) != null);
    try std.testing.expect(problem(.{
        .name = "both",
        .reason = "Asks",
        .body = "a",
        .src = "https://x.test/a.js",
    }) != null);
}

test "a script's fingerprint follows its address or its file" {
    const first = fingerprint(.{
        .name = "pixel",
        .reason = "Counts",
        .src = "https://x.test/a.js",
    });
    const moved = fingerprint(.{
        .name = "pixel",
        .reason = "Counts, said differently",
        .src = "https://x.test/b.js",
    });
    const reworded = fingerprint(.{
        .name = "pixel",
        .reason = "Counts, said differently",
        .src = "https://x.test/a.js",
    });

    try std.testing.expect(!std.mem.eql(u8, &first, &moved));
    try std.testing.expectEqualSlices(u8, &first, &reworded);
}
