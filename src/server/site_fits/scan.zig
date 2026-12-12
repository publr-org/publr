//! What a site's own files use of Publr and of its plugins, read from their text: the
//! functions templates call (`Publr.build.getCollection`), the directives (`set:markdown`)
//! and the operations pages and scripts ask for by a name written out
//! (`/_actions/app.orders.add`). Each with its line. Nothing is compiled or run.

const std = @import("std");

/// How many uses one file is read for.
pub const uses_max: u32 = 4096;

pub const Kind = enum {
    /// `Publr.build.<name>` or `Publr.request.<name>`.
    function,
    /// `set:<name>`.
    directive,
    /// An operation, without the `app.` that pages put in front.
    operation,
    /// An operation whose name is put together while the page runs: it cannot be read here.
    unread,
};

pub const Use = struct {
    kind: Kind,
    /// As the file has it: `Publr.build.getCollection`, `set:markdown`, `orders.add`.
    name: []const u8,
    line: u32,
};

pub const Part = enum {
    /// A template or a helper it imports: Publr's functions and directives count.
    template,
    /// A script for the browser, where `Publr` is another thing.
    script,
};

/// What comes right before an operation's name.
const Before = struct {
    text: []const u8,
    /// A quote follows first: `call('orders.view')`.
    quoted: bool = false,
    /// With no whole name after it, it is one put together while running.
    always_operation: bool = false,
};
const befores = [_]Before{
    .{
        .text = "_actions/",
        .always_operation = true,
    },
    .{
        .text = "/api/",
    },
    .{
        .text = ".call(",
        .quoted = true,
    },
    .{
        .text = ".query(",
        .quoted = true,
    },
};

/// The uses in `source`, in the order of their lines.
pub fn uses(arena: std.mem.Allocator, source: []const u8, part: Part) ![]const Use {
    std.debug.assert(source.len < std.math.maxInt(u32));

    var found: std.ArrayList(Use) = .empty;
    const text = try without_comments(arena, source);

    for (befores) |before| {
        try operations(arena, &found, text, before);
    }

    if (part == .template) {
        const markup = try without_scripts(arena, text);

        try functions(arena, &found, markup, "Publr.build.");
        try functions(arena, &found, markup, "Publr.request.");
        try directives(arena, &found, markup);
    }

    std.mem.sort(Use, found.items, {}, earlier);

    return found.items;
}

fn earlier(_: void, left: Use, right: Use) bool {
    return left.line < right.line;
}

fn add(
    arena: std.mem.Allocator,
    found: *std.ArrayList(Use),
    text: []const u8,
    at: u64,
    use: Use,
) !void {
    std.debug.assert(at <= text.len);

    if (found.items.len == uses_max) {
        return;
    }

    var placed = use;

    placed.line = @intCast(std.mem.count(u8, text[0..at], "\n") + 1);
    try found.append(arena, placed);
}

fn operations(
    arena: std.mem.Allocator,
    found: *std.ArrayList(Use),
    text: []const u8,
    before: Before,
) !void {
    std.debug.assert(before.text.len > 0);

    var from: usize = 0;

    while (std.mem.indexOfPos(u8, text, from, before.text)) |at| {
        var start = at + before.text.len;

        from = start;

        if (before.quoted) {
            while (start < text.len and std.ascii.isWhitespace(text[start])) {
                start += 1;
            }

            if (start == text.len or std.mem.indexOfScalar(u8, "'\"`", text[start]) == null) {
                continue;
            }

            start += 1;
        }

        const name = word(text[start..], true);
        const end = start + name.len;
        const own = if (std.mem.startsWith(u8, name, "app.")) name["app.".len..] else name;
        // What may follow a whole name, and never a part of one.
        const ended = "'\"`?#<) \n";
        const whole = end < text.len and std.mem.indexOfScalar(u8, ended, text[end]) != null;

        if (whole and operation_name(own)) {
            try add(arena, found, text, at, .{
                .kind = .operation,
                .name = own,
                .line = 0,
            });
        } else if (before.always_operation) {
            try add(arena, found, text, at, .{
                .kind = .unread,
                .name = name,
                .line = 0,
            });
        }
    }
}

fn functions(
    arena: std.mem.Allocator,
    found: *std.ArrayList(Use),
    text: []const u8,
    prefix: []const u8,
) !void {
    std.debug.assert(prefix.len > 0);

    var from: usize = 0;

    while (std.mem.indexOfPos(u8, text, from, prefix)) |at| {
        from = at + prefix.len;

        const name = word(text[from..], false);
        // `MyPublr.build.x` is something else.
        const apart = at == 0 or !(std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_');

        if (name.len == 0 or !apart) {
            continue;
        }

        try add(arena, found, text, at, .{
            .kind = .function,
            .name = text[at .. from + name.len],
            .line = 0,
        });
    }
}

fn directives(arena: std.mem.Allocator, found: *std.ArrayList(Use), text: []const u8) !void {
    const prefix = "set:";
    var from: usize = 0;

    std.debug.assert(text.len < std.math.maxInt(u32));

    while (std.mem.indexOfPos(u8, text, from, prefix)) |at| {
        from = at + prefix.len;

        const name = word(text[from..], false);
        const end = from + name.len;
        // An attribute: a space before it, a value after it.
        const attribute = at > 0 and std.ascii.isWhitespace(text[at - 1]) and
            end < text.len and text[end] == '=';

        if (name.len == 0 or !attribute) {
            continue;
        }

        try add(arena, found, text, at, .{
            .kind = .directive,
            .name = text[at..end],
            .line = 0,
        });
    }
}

fn word(text: []const u8, dots: bool) []const u8 {
    var end: usize = 0;

    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and !(dots and byte == '.')) {
            break;
        }

        end += 1;
    }

    std.debug.assert(end <= text.len);

    return text[0..end];
}

/// `orders.add`: words with a dot between them, each starting with a letter.
fn operation_name(name: []const u8) bool {
    var words = std.mem.splitScalar(u8, name, '.');
    var count: u32 = 0;

    while (words.next()) |one| {
        if (one.len == 0 or !std.ascii.isLower(one[0])) {
            return false;
        }

        count += 1;
    }

    std.debug.assert(count > 0);

    return count > 1;
}

/// `source` with its comments turned into spaces, every line where it was. What only looks
/// like a comment (`//` inside a string, after a space) hides a use and never invents one.
fn without_comments(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    const text = try arena.dupe(u8, source);

    blank(text, "<!--", "-->");
    blank(text, "/*", "*/");

    var from: usize = 0;

    while (std.mem.indexOfPos(u8, text, from, "//")) |at| {
        from = at + 2;

        const before = if (at == 0) '\n' else text[at - 1];
        // Not `https://` and not `"//cdn"`.
        const comment = std.ascii.isWhitespace(before) or
            std.mem.indexOfScalar(u8, ";{}(),", before) != null;

        if (!comment) {
            continue;
        }

        const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;

        @memset(text[at..end], ' ');
        from = end;
    }

    std.debug.assert(text.len == source.len);

    return text;
}

/// `text` without what its `<script>` elements hold: there `Publr` is the browser's.
fn without_scripts(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const copy = try arena.dupe(u8, text);

    blank(copy, "<script", "</script>");
    std.debug.assert(copy.len == text.len);

    return copy;
}

/// Everything from each `open` through its `close` turned into spaces; its lines stay.
fn blank(text: []u8, open: []const u8, close: []const u8) void {
    std.debug.assert(open.len > 0 and close.len > 0);

    var from: usize = 0;

    while (std.mem.indexOfPos(u8, text, from, open)) |at| {
        const closed = std.mem.indexOfPos(u8, text, at + open.len, close) orelse return;
        const end = closed + close.len;

        for (text[at..end]) |*byte| {
            if (byte.* != '\n') {
                byte.* = ' ';
            }
        }

        from = end;
    }
}

test "a template's functions, directives and operations are found with their lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const found = try uses(arena_state.allocator(),
        \\---
        \\// Publr.build.commented('x') is not a use
        \\const teas = Publr.build.getCollection('tea');
        \\const cart = Publr.request.call('app.orders.view', {});
        \\---
        \\<!-- <form action="/_actions/app.orders.gone"> -->
        \\<form action="/_actions/app.orders.add">
        \\  <div class="inset:4" set:markdown={teas.text} /> https://x.example/api/nothing
        \\<form action={"/_actions/app." + step.plugin + ".choose"}>
        \\<script>Publr.request.browserOnly(); fetch("/api/record.list?limit=2")</script>
    , .template);
    const expected = [_]Use{
        .{
            .kind = .function,
            .name = "Publr.build.getCollection",
            .line = 3,
        },
        .{
            .kind = .operation,
            .name = "orders.view",
            .line = 4,
        },
        .{
            .kind = .function,
            .name = "Publr.request.call",
            .line = 4,
        },
        .{
            .kind = .operation,
            .name = "orders.add",
            .line = 7,
        },
        .{
            .kind = .directive,
            .name = "set:markdown",
            .line = 8,
        },
        .{
            .kind = .unread,
            .name = "app.",
            .line = 9,
        },
        .{
            .kind = .operation,
            .name = "record.list",
            .line = 10,
        },
    };

    try std.testing.expectEqual(expected.len, found.len);

    for (expected, found) |wanted, got| {
        try std.testing.expectEqual(wanted.kind, got.kind);
        try std.testing.expectEqualStrings(wanted.name, got.name);
        try std.testing.expectEqual(wanted.line, got.line);
    }
}

test "a browser script is read for operations only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const found = try uses(arena_state.allocator(),
        \\Publr.request.anything();
        \\fetch(`${base}_actions/app.${plugin}.${verb}`);
        \\fetch(`/_actions/app.${plugin}.${verb}`);
        \\parts.slice.call("a b"); ctx.call("email_inbox.empty");
    , .script);

    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqual(Kind.unread, found[0].kind);
    try std.testing.expectEqual(Kind.unread, found[1].kind);
    try std.testing.expectEqualStrings("email_inbox.empty", found[2].name);
}
