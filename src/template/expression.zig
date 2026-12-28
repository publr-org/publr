//! Expressions inside `{...}`: each is JavaScript, compiled with the template; and the text
//! helpers the rest of the reader shares.

const std = @import("std");
const ast = @import("ast.zig");
const compile = @import("compile.zig");

const Compiler = compile.Compiler;
const Error = compile.Error;
const Expr = ast.Expr;

pub fn expression(compiler: *Compiler, text: []const u8) Error!Expr {
    std.debug.assert(text.len < 1 << 20);
    std.debug.assert(compiler.template.compiling);

    return @import("javascript/compile.zig").expression(compiler, text);
}

/// Writes the value an expression gives where it stands, as JSX writes it.
pub fn write_value(compiler: *Compiler, value: Expr) Error!void {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(value.index < 1 << 20);

    try compiler.push(.{
        .value = .{
            .index = value.index,
            .text_only = compiler.text_only_depth > 0,
        },
    });
}

/// The `}` closing the `{` at `start`: the end of the JavaScript expression inside.
pub fn expression_end(compiler: *Compiler, text: []const u8, start: u32) Error!u32 {
    std.debug.assert(start < text.len);
    std.debug.assert(text[start] == '{');

    const syntax = @import("pjsx_syntax").template_syntax;

    return start + (syntax.syntax.expressionEnd(
        compiler.arena,
        text[start..],
        compiler.template.rel,
        .{
            .void_elements = compiler.writes_html(),
        },
    ) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return compiler.fail("JavaScript syntax: {s}", .{syntax.lastError()});
    });
}

/// The page's words a template calls, `Publr.<name>(…)`: the template features list them.
pub const words_functions = [_][]const u8{ "t", "tn", "tx" };

// ---- text helpers ------------------------------------------------------------------

pub const Parts = struct {
    frontmatter: []const u8,
    body: []const u8,
};

/// `---` fences at column 0 delimit the frontmatter; without a first-line fence, the
/// whole file is body.
pub fn split_template(source: []const u8) Parts {
    const first_end = line_end(source, 0);

    std.debug.assert(first_end <= source.len);

    if (!is_fence(source[0..first_end])) {
        return .{
            .frontmatter = "",
            .body = source,
        };
    }

    const frontmatter_start = past_newline(source, first_end);
    var position = frontmatter_start;

    while (position < source.len) {
        const end = line_end(source, position);

        if (is_fence(source[position..end])) {
            return .{
                .frontmatter = source[frontmatter_start..position],
                .body = source[past_newline(source, end)..],
            };
        }

        position = past_newline(source, end);
    }

    return .{
        .frontmatter = "",
        .body = source,
    };
}

fn is_fence(text: []const u8) bool {
    std.debug.assert(std.mem.indexOfScalar(u8, text, '\n') == null);

    if (text.len < 3 or !std.mem.startsWith(u8, text, "---")) {
        return false;
    }

    for (text[3..]) |byte| {
        if (byte != ' ' and byte != '\t') {
            return false;
        }
    }

    return true;
}

fn line_end(source: []const u8, start: u32) u32 {
    std.debug.assert(start <= source.len);

    var index = start;

    while (index < source.len) : (index += 1) {
        if (source[index] == '\n') {
            return if (index > start and source[index - 1] == '\r') index - 1 else index;
        }
    }

    std.debug.assert(index == source.len);

    return @intCast(source.len);
}

fn past_newline(source: []const u8, end: u32) u32 {
    std.debug.assert(end <= source.len);

    var index = end;

    if (index < source.len and source[index] == '\r') {
        index += 1;
    }

    if (index < source.len and source[index] == '\n') {
        index += 1;
    }

    return index;
}

pub fn is_identifier(text: []const u8) bool {
    std.debug.assert(text.len < 1 << 20);

    if (text.len == 0 or std.ascii.isDigit(text[0])) {
        return false;
    }

    for (text) |byte| {
        if (!is_identifier_char(byte)) {
            return false;
        }
    }

    return true;
}

fn is_identifier_char(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$';
}

test "the frontmatter is fenced by --- at column 0" {
    const fenced = split_template("---\nconst alpha = 1;\n---\n<p>hi</p>");
    try std.testing.expectEqualStrings("const alpha = 1;\n", fenced.frontmatter);
    try std.testing.expectEqualStrings("<p>hi</p>", fenced.body);

    const windows = split_template("---\r\nx\r\n---\r\nbody");
    try std.testing.expectEqualStrings("x\r\n", windows.frontmatter);
    try std.testing.expectEqualStrings("body", windows.body);

    const bare = split_template("<p>only body</p>");
    try std.testing.expectEqualStrings("", bare.frontmatter);
    try std.testing.expectEqualStrings("<p>only body</p>", bare.body);

    const unclosed = split_template("---\nnever closed\n");
    try std.testing.expectEqualStrings("", unclosed.frontmatter);
    try std.testing.expect(std.mem.startsWith(u8, unclosed.body, "---"));
}

test "an identifier is letters, digits, _ and $, not starting with a digit" {
    try std.testing.expect(is_identifier("post_1$"));
    try std.testing.expect(!is_identifier("1post"));
    try std.testing.expect(!is_identifier(""));
    try std.testing.expect(!is_identifier("a-b"));
}
