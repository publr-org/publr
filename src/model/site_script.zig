//! A script a plugin may put on the site's pages (`.site_scripts`): loaded from an address
//! (`src`) or written into the page from a file inside the plugin (`body`), with the settings
//! the site owner fills in (a container ID), each required or not. An address names a setting
//! as `{name}`, after its host. It reaches a page only when an administrator approved it as
//! it is now (the approval keeps its fingerprint, so a new version that changes the address
//! or the file asks again) and every required setting is filled in.
const std = @import("std");

pub const scripts_max: u32 = 8;
pub const name_len_max: u32 = 32;
pub const reason_len_max: u32 = 200;
pub const src_len_max: u32 = 1024;
pub const body_bytes_max: u32 = 64 << 10;
/// Hex of a SHA-256.
pub const fingerprint_len: u32 = 64;
pub const settings_max: u32 = 8;
pub const label_len_max: u32 = 80;
pub const help_len_max: u32 = 200;
pub const value_len_max: u32 = 200;

/// A value the site owner fills in for a script: written into its address where it says
/// `{name}`, and onto the script as `data-<name>`.
pub const Setting = struct {
    /// Lower-case letters, digits and `_`: `{container}` in the address
    name: []const u8,
    /// What the owner fills in: "Container ID"
    label: []const u8,
    /// Where to find it: "In Google Tag Manager, Admin › Install"
    help: []const u8 = "",
    /// The script stays off the pages until it is filled in
    required: bool = false,
};

pub const SiteScript = struct {
    /// The plugin's own name for it (`pixel`, `banner`): lower-case letters, digits, `_`
    name: []const u8,
    /// What it does on the pages, for the administrator who approves it
    reason: []const u8,
    /// Where it loads from: an `https://` address; empty when it is a file
    src: []const u8 = "",
    /// The file's text, written into the page; empty when it loads from `src`
    body: []const u8 = "",
    /// What the site owner fills in for it, at most 8
    settings: []const Setting = &.{},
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

    if (settings_problem(script.settings)) |why| {
        return why;
    }

    if (from_src) {
        const https = std.mem.startsWith(u8, script.src, "https://");

        if (!https or script.src.len > src_len_max or has_quote_or_space(script.src)) {
            return "a `.src` that is an https address of at most 1024 characters";
        }

        return placeholders_problem(script);
    }

    if (script.body.len > body_bytes_max) {
        return "a file of at most 64 KiB";
    }

    if (std.ascii.findIgnoreCasePosLinear(script.body, 0, "</script") != null) {
        return "a file that never writes `</script`";
    }

    return null;
}

fn settings_problem(settings: []const Setting) ?[]const u8 {
    std.debug.assert(settings_max > 0);

    if (settings.len > settings_max) {
        return "at most 8 `.settings`";
    }

    for (settings, 0..) |setting, index| {
        if (!valid_name(setting.name)) {
            return "each setting's `.name` of 1 to 32 lower-case letters, digits and `_`";
        }

        if (setting.label.len == 0 or setting.label.len > label_len_max) {
            return "each setting's `.label` of 1 to 80 characters";
        }

        if (setting.help.len > help_len_max) {
            return "each setting's `.help` of at most 200 characters";
        }

        for (settings[0..index]) |before| {
            if (std.mem.eql(u8, before.name, setting.name)) {
                return "settings with names of their own";
            }
        }
    }

    return null;
}

/// Each `{name}` in the address names a setting, and none is in its host: the address goes
/// to the host the plugin declared, whatever is filled in.
fn placeholders_problem(script: SiteScript) ?[]const u8 {
    std.debug.assert(std.mem.startsWith(u8, script.src, "https://"));

    const after_scheme = script.src["https://".len..];
    const host_end = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;

    if (std.mem.indexOfAny(u8, after_scheme[0..host_end], "{}") != null) {
        return "a `.src` whose host names no setting: `{name}` only after the first `/`";
    }

    var rest: []const u8 = after_scheme[host_end..];

    while (std.mem.indexOfAny(u8, rest, "{}")) |at| {
        if (rest[at] == '}') {
            return "a `.src` whose braces each enclose a setting's name";
        }

        const close = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse
            return "a `.src` whose braces each enclose a setting's name";

        if (setting_of(script, rest[at + 1 .. close]) == null) {
            return "a `.src` that names only declared settings in `{name}`";
        }

        rest = rest[close + 1 ..];
    }

    return null;
}

/// The setting called `name`; null when the script declares none by that name.
pub fn setting_of(script: SiteScript, name: []const u8) ?Setting {
    std.debug.assert(script.settings.len <= settings_max);

    for (script.settings) |setting| {
        if (std.mem.eql(u8, setting.name, name)) {
            return setting;
        }
    }

    return null;
}

/// Why `value` cannot be kept for a setting, or null when it can: at most 200 characters,
/// none of them a control character.
pub fn value_problem(value: []const u8) ?[]const u8 {
    std.debug.assert(value_len_max > 0);

    if (value.len > value_len_max) {
        return "At most 200 characters";
    }

    for (value) |char| {
        if (char < ' ' or char == 0x7f) {
            return "Letters, digits and punctuation only";
        }
    }

    return null;
}

/// A setting's value as the site keeps it.
pub const Value = struct {
    name: []const u8,
    value: []const u8,
};

/// The address with each `{name}` filled in from `values`, percent-encoded; a setting with
/// no value fills in nothing.
pub fn filled_src(
    arena: std.mem.Allocator,
    script: SiteScript,
    values: []const Value,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(script.src.len > 0);
    std.debug.assert(values.len <= settings_max);

    var out: std.ArrayList(u8) = .empty;
    var rest: []const u8 = script.src;

    while (std.mem.indexOfScalar(u8, rest, '{')) |at| {
        const close = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse break;

        try out.appendSlice(arena, rest[0..at]);
        try encode(arena, &out, value_of(values, rest[at + 1 .. close]));
        rest = rest[close + 1 ..];
    }

    try out.appendSlice(arena, rest);

    return out.items;
}

fn value_of(values: []const Value, name: []const u8) []const u8 {
    std.debug.assert(values.len <= settings_max);

    for (values) |one| {
        if (std.mem.eql(u8, one.name, name)) {
            return one.value;
        }
    }

    return "";
}

fn encode(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(value.len <= value_len_max);

    for (value) |char| {
        const plain = std.ascii.isAlphanumeric(char) or char == '-' or char == '_' or
            char == '.' or char == '~';

        if (plain) {
            try out.append(arena, char);
        } else {
            try out.print(arena, "%{X:0>2}", .{char});
        }
    }
}

/// Whether every required setting has a value in `values`.
pub fn ready(script: SiteScript, values: []const Value) bool {
    std.debug.assert(script.settings.len <= settings_max);

    for (script.settings) |setting| {
        if (setting.required and value_of(values, setting.name).len == 0) {
            return false;
        }
    }

    return true;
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

test "settings: named in the address after the host, filled in encoded, required ones first" {
    const gtm: SiteScript = .{
        .name = "gtm",
        .reason = "Google Tag Manager",
        .src = "https://www.googletagmanager.com/gtm.js?id={container}",
        .settings = &.{.{
            .name = "container",
            .label = "Container ID",
            .required = true,
        }},
    };

    try std.testing.expectEqual(null, problem(gtm));
    try std.testing.expect(!ready(gtm, &.{}));
    try std.testing.expect(ready(gtm, &.{.{
        .name = "container",
        .value = "GTM-AB1",
    }}));

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const filled = try filled_src(arena_state.allocator(), gtm, &.{.{
        .name = "container",
        .value = "GTM-AB 1&x",
    }});

    try std.testing.expectEqualStrings(
        "https://www.googletagmanager.com/gtm.js?id=GTM-AB%201%26x",
        filled,
    );

    var host = gtm;
    host.src = "https://{container}.example.com/x.js";
    try std.testing.expect(problem(host) != null);

    var unknown = gtm;
    unknown.src = "https://cdn.example.com/{nope}.js";
    try std.testing.expect(problem(unknown) != null);
    try std.testing.expect(value_problem("tab\there") != null);
}
