//! `{...}` in child position: one JavaScript expression, its value written as JSX writes it.

const std = @import("std");
const compile = @import("compile.zig");
const expression = @import("expression.zig");

const Compiler = compile.Compiler;
const Error = compile.Error;

pub fn child(compiler: *Compiler, inner: []const u8) Error!void {
    std.debug.assert(compiler.template.compiling);

    const trimmed = std.mem.trim(u8, inner, " \t\r\n");

    if (trimmed.len == 0 or comments_only(trimmed)) {
        return;
    }

    try expression.write_value(compiler, try expression.expression(compiler, trimmed));
}

fn comments_only(text: []const u8) bool {
    std.debug.assert(text.len < 1 << 20);
    var rest = text;

    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.indexOf(u8, rest[2..], "*/") orelse return false;
            rest = rest[end + 4 ..];
        } else if (std.mem.startsWith(u8, rest, "//")) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return true;
            rest = rest[end..];
        } else {
            return false;
        }

        rest = std.mem.trim(u8, rest, " \t\r\n");
    }

    return true;
}
