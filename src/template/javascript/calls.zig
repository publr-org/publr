//! What a template's source is checked for when the app loads, beyond its syntax: the
//! things that would fail every render anyway, refused at once with what to write instead
//! (another framework's vocabulary, a redirect outside a page, the literal arguments
//! Publr's calls take in a fixed shape), and randomness in a page built ahead, warned of.
const std = @import("std");
const syntax = @import("pjsx_syntax").template_syntax;
const core = @import("../compile.zig");
const Compiler = core.Compiler;
const Node = syntax.ast.Node;

/// `source` is the text `value`'s offsets are in.
pub fn check(compiler: *Compiler, value: *const Node, source: []const u8) core.Error!void {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(value.end >= value.start);

    if (value.isIdentifier("Astro")) {
        return compiler.fail(
            "the Publr format has no Astro vocabulary: a page reads through Publr.build " ++
                "and Publr.request, and a component its props",
            .{},
        );
    }

    // The clock and randomness are what a page reads too: one that shows the time is not
    // the same bytes every render.
    if (value.isIdentifier("Date") or value.isIdentifier("Math")) {
        compiler.template.reads_data = true;
    }

    if (value.type == .MemberExpression and !value.computed) {
        return random(compiler, value, source);
    }

    if (value.type == .CallExpression) {
        try words_call(compiler, value);
        return publr_call(compiler, value);
    }
}

/// `Publr.t`, `Publr.tx` and `Publr.tn` take their texts as literal strings: only those reach
/// the `.pot` translators are given. The values in `{ name: value }` stay free.
fn words_call(compiler: *Compiler, call: *const Node) core.Error!void {
    std.debug.assert(call.type == .CallExpression);

    const callee = call.callee orelse return;

    const on_publr = callee.type == .MemberExpression and !callee.computed and
        callee.object.?.isIdentifier("Publr");

    if (!on_publr) {
        return;
    }

    const name = callee.property.?.name;
    // The texts each takes first: tx's context and text, tn's one and other.
    const texts: u32 = if (std.mem.eql(u8, name, "t"))
        1
    else if (std.mem.eql(u8, name, "tx") or std.mem.eql(u8, name, "tn"))
        2
    else
        return;

    for (call.arguments[0..@min(texts, call.arguments.len)]) |argument| {
        if (!literal_text(argument)) {
            return compiler.fail(
                "Publr.{s} takes its texts as literal strings, so translators are given them: " ++
                    "write each text in the call (Publr.t('Held'), one call per text where a " ++
                    "value chooses between them); values go in {{ name: value }} as " ++
                    "placeholders (Publr.t('On {{version}}', {{ version }}))",
                .{name},
            );
        }
    }
}

/// A string literal, or a template literal with no `${…}` in it.
fn literal_text(argument: *const Node) bool {
    if (argument.stringValue() != null) {
        return true;
    }

    return argument.type == .TemplateLiteral and argument.expressions.len == 0;
}

/// Said on the line before a `Math.random()` that is meant: no warning.
pub const random_on_purpose = "publr: random on purpose";

/// `Math.random()` in a template built ahead (or a helper one may use) draws a new page on
/// every build: warned of, so one used without meaning it is found. A dynamic template is
/// drawn per request anyway.
fn random(compiler: *Compiler, value: *const Node, source: []const u8) core.Error!void {
    std.debug.assert(value.type == .MemberExpression);
    std.debug.assert(!value.computed);

    const is_random = value.object.?.isIdentifier("Math") and
        std.mem.eql(u8, value.property.?.name, "random");

    if (!is_random or compiler.template.dynamic) {
        return;
    }

    const at = @min(value.start, source.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |end| end else 0;
    const before_start = if (std.mem.lastIndexOfScalar(u8, source[0..line_start], '\n')) |end|
        end
    else
        0;

    if (std.mem.indexOf(u8, source[before_start..at], random_on_purpose) != null) {
        return;
    }

    try compiler.warn(
        "Math.random() in a page built ahead draws a new page on every build: it is " ++
            "rewritten and its cache purged each time, and a static island's placeholder " ++
            "will not match it. Meant? Say so on the line before: // " ++ random_on_purpose ++
            ". Not meant? A seeded generator keeps the same pattern from build to build",
        .{},
    );
}

/// `Publr.request.<call>(…)` with a literal argument the call takes in a fixed shape.
fn publr_call(compiler: *Compiler, call: *const Node) core.Error!void {
    std.debug.assert(call.type == .CallExpression);

    const callee = call.callee orelse return;

    if (callee.type != .MemberExpression or callee.computed) {
        return;
    }

    const scope = callee.object.?;
    const publr = scope.type == .MemberExpression and !scope.computed and
        scope.object.?.isIdentifier("Publr");

    if (!publr) {
        return;
    }

    const name = callee.property.?.name;
    const literal = if (call.arguments.len > 0) call.arguments[0].stringValue() else null;

    std.debug.assert(name.len > 0);

    if (std.mem.eql(u8, name, "redirect") and compiler.template.kind != .page) {
        return compiler.fail("only a page can redirect, not a layout or a component", .{});
    }

    const text = literal orelse return;

    if (std.mem.eql(u8, name, "header") or std.mem.eql(u8, name, "cookie")) {
        if (text.len == 0) {
            return compiler.fail("{s}() names one: {s}('accept-language')", .{ name, name });
        }
    }

    if (std.mem.eql(u8, name, "userField") and dots(text) != 1) {
        return compiler.fail("userField() names `<group>.<field>`: {s}", .{text});
    }

    if (std.mem.eql(u8, name, "call") and !operation_name(text)) {
        return compiler.fail(
            "call() names an operation, `<namespace>.<verb>` or `app.<feature>.<verb>`: {s}",
            .{text},
        );
    }
}

fn dots(text: []const u8) u32 {
    std.debug.assert(text.len < 1 << 20);

    var count: u32 = 0;

    for (text) |byte| {
        count += @intFromBool(byte == '.');
    }

    return count;
}

/// `orders.list`, or `app.cart.add` for an app's own operation.
fn operation_name(text: []const u8) bool {
    std.debug.assert(text.len < 1 << 20);

    const parts = dots(text);
    const edges = text.len > 0 and text[0] != '.' and text[text.len - 1] != '.' and
        std.mem.indexOf(u8, text, "..") == null;

    if (std.mem.startsWith(u8, text, "app.")) {
        return edges and parts == 2;
    }

    return edges and parts == 1;
}

test "an operation is <namespace>.<verb>, or app.<feature>.<verb>" {
    try std.testing.expect(operation_name("orders.list"));
    try std.testing.expect(operation_name("app.cart.add"));
    try std.testing.expect(!operation_name("welcome"));
    try std.testing.expect(!operation_name("app.welcome"));
    try std.testing.expect(!operation_name("a..b"));
    try std.testing.expect(!operation_name(".a"));
}
