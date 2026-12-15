//! The body of a template: markup passed through verbatim, tags with their attributes
//! and children, `<slot />`, and the hand-off to components and `{...}` constructs.

const std = @import("std");
const address = @import("../model/app/address.zig");
const srcset = @import("../model/app/srcset.zig");
const ast = @import("ast.zig");
const compile = @import("compile.zig");
const expression = @import("expression.zig");
const blocks = @import("blocks.zig");
const components = @import("components.zig");
const page_types = @import("page_types.zig");

const Compiler = compile.Compiler;
const Error = compile.Error;
const Node = ast.Node;

pub const attributes_max: u32 = 128;
/// Where an app's generated assets are, in its templates and under its mount.
const assets_prefix = "/_app/";

const void_elements = [_][]const u8{
    "area",  "base", "br",   "col",    "embed", "hr",  "img",
    "input", "link", "meta", "source", "track", "wbr",
};

/// Reads markup until the end of the source, or until `</close>` when inside an element.
pub fn parse(compiler: *Compiler, close: ?[]const u8) Error!void {
    try compiler.descend();
    defer compiler.ascend();

    std.debug.assert(compiler.depth > 0);

    while (compiler.position < compiler.source.len) {
        const rest = compiler.source[compiler.position..];

        if (std.mem.startsWith(u8, rest, "</")) {
            const closed = try closing_tag(compiler, rest, close);

            if (closed) {
                return;
            }

            continue;
        }

        if (try passthrough(compiler, rest)) {
            continue;
        }

        if (starts_with_tag(rest, "slot")) {
            try slot_tag(compiler, rest);
            continue;
        }

        if (std.mem.startsWith(u8, rest, "{/*")) {
            const end = std.mem.indexOf(u8, rest, "*/}") orelse {
                return compiler.fail("unterminated JS comment", .{});
            };
            compiler.position += @intCast(end + "*/}".len);
            continue;
        }

        if (rest[0] == '{') {
            const end = try expression.expression_end(compiler, rest, 0);
            compiler.position += end + 1;
            try blocks.child(compiler, rest[1..end]);
            continue;
        }

        if (rest[0] == '<' and rest.len > 1 and std.ascii.isAlphabetic(rest[1])) {
            try tag(compiler);
            continue;
        }

        try text_run(compiler, rest);
    }

    if (close) |expected| {
        return compiler.fail("missing </{s}>", .{expected});
    }
}

/// `</name>`: true when it closes the element being read; a stray one is refused.
fn closing_tag(compiler: *Compiler, rest: []const u8, close: ?[]const u8) Error!bool {
    std.debug.assert(std.mem.startsWith(u8, rest, "</"));

    const end = std.mem.indexOfScalar(u8, rest, '>') orelse {
        return compiler.fail("unterminated closing tag: {s}", .{compiler.excerpt(rest)});
    };
    const name = std.mem.trim(u8, rest[2..end], " \t\r\n");
    const expected = close orelse {
        return compiler.fail("stray closing tag </{s}>", .{name});
    };

    if (!std.mem.eql(u8, name, expected)) {
        return compiler.fail("</{s}> closes an open <{s}>", .{ name, expected });
    }

    compiler.position += @intCast(end + 1);

    std.debug.assert(compiler.position <= compiler.source.len);

    return true;
}

/// Comments, declarations, `<script>` and `<style>` go through untouched.
fn passthrough(compiler: *Compiler, rest: []const u8) Error!bool {
    std.debug.assert(rest.len > 0);

    if (std.mem.startsWith(u8, rest, "<!--")) {
        const end = std.mem.indexOf(u8, rest, "-->") orelse {
            return compiler.fail("unterminated comment: {s}", .{compiler.excerpt(rest)});
        };

        try take_static(compiler, rest, @intCast(end + 3));

        return true;
    }

    if (std.mem.startsWith(u8, rest, "<!")) {
        const end = std.mem.indexOfScalar(u8, rest, '>') orelse {
            return compiler.fail("unterminated declaration: {s}", .{compiler.excerpt(rest)});
        };

        try take_static(compiler, rest, @intCast(end + 1));

        return true;
    }

    const script = starts_with_tag(rest, "script");
    const style = starts_with_tag(rest, "style");

    if (script and try @import("json_script.zig").take(compiler, rest)) {
        return true;
    }

    if (script or style) {
        try literal_attributes(compiler, rest, if (script) "script" else "style");

        const closing: []const u8 = if (script) "</script>" else "</style>";
        const end = std.mem.indexOf(u8, rest, closing) orelse {
            return compiler.fail("unterminated {s}", .{closing[2 .. closing.len - 1]});
        };
        const taken: u32 = if (script) try script_source(compiler, rest[0..end]) else 0;

        // Its text is code, written as it is: never collapsed with the markup around it, so
        // a `//` comment ends where its line does.
        try compiler.flush();
        compiler.literal_depth += 1;
        try take_static(compiler, rest[taken..], @intCast(end + closing.len - taken));
        try compiler.flush();
        compiler.literal_depth -= 1;
        compiler.pending_space = false;

        return true;
    }

    return false;
}

/// A `<script>` or `<style>` is written out as it is, so an `{expression}` in its opening
/// tag would reach the page as text: refused, with the file's line.
fn literal_attributes(compiler: *Compiler, rest: []const u8, element: []const u8) Error!void {
    std.debug.assert(starts_with_tag(rest, element));

    const tag_end = std.mem.indexOfScalar(u8, rest, '>') orelse rest.len;
    const opening = rest[0..tag_end];
    var at: u32 = 0;

    while (std.mem.indexOfScalarPos(u8, opening, at, '=')) |equals| {
        const value = std.mem.trimStart(u8, opening[equals + 1 ..], " \t\r\n");

        at = @intCast(equals + 1);

        if (value.len == 0 or value[0] != '{') {
            continue;
        }

        const name_end = std.mem.trimEnd(u8, opening[0..equals], " \t\r\n");
        const name_at = std.mem.lastIndexOfAny(u8, name_end, " \t\r\n") orelse 0;
        const name = std.mem.trimStart(u8, name_end[name_at..], " \t\r\n");

        const literal = if (std.mem.eql(u8, element, "script"))
            "Give a literal address: `src=\"/app.js\"` is put under the site's base " ++
                "path by itself"
        else
            "Give a literal value";

        return compiler.fail(
            "line {d}: <{s}> is written out as it is, so `{s}={{...}}` would reach the page " ++
                "as text. {s}",
            .{ line_of(compiler, @intCast(equals)), element, name, literal },
        );
    }

    std.debug.assert(at <= opening.len);
}

/// The line of the template's file `ahead` bytes past where the compiler is, from 1.
fn line_of(compiler: *const Compiler, ahead: u32) u32 {
    const file = compiler.template.source;
    const start = @intFromPtr(file.ptr);
    const here = @intFromPtr(compiler.source.ptr);

    const past = @min(compiler.position + ahead, compiler.source.len);

    // Text parsed on its own (an expression's markup) is a part of the file, or counted alone.
    if (here < start or here > start + file.len) {
        return @intCast(std.mem.count(u8, compiler.source[0..past], "\n") + 1);
    }

    const at = @min(here - start + past, file.len);

    std.debug.assert(at <= file.len);

    return @intCast(std.mem.count(u8, file[0..at], "\n") + 1);
}

/// A script's `src="/…"` under the base the project is served at, as any other address in
/// an attribute is; the rest of the element goes through untouched. How much it wrote.
fn script_source(compiler: *Compiler, element: []const u8) Error!u32 {
    std.debug.assert(starts_with_tag(element, "script"));

    const marker = " src=\"";
    const tag_end = std.mem.indexOfScalar(u8, element, '>') orelse element.len;
    const at = std.mem.indexOf(u8, element[0..tag_end], marker) orelse return 0;
    const value_at: u32 = @intCast(at + marker.len);

    if (!root_path(element[value_at..tag_end])) {
        return 0;
    }

    try take_static(compiler, element, value_at);
    try compiler.push(.url_base);

    std.debug.assert(value_at < tag_end);

    return value_at;
}

fn take_static(compiler: *Compiler, rest: []const u8, len: u32) Error!void {
    std.debug.assert(len <= rest.len);
    std.debug.assert(len > 0);

    try compiler.static(rest[0..len]);
    compiler.position += len;
}

/// Text up to the next `<` or `{`.
fn text_run(compiler: *Compiler, rest: []const u8) Error!void {
    std.debug.assert(rest.len > 0);

    var len: u32 = 1;

    while (len < rest.len and rest[len] != '<' and rest[len] != '{') {
        len += 1;
    }

    std.debug.assert(len <= rest.len);

    try take_static(compiler, rest, len);
}

fn slot_tag(compiler: *Compiler, rest: []const u8) Error!void {
    std.debug.assert(starts_with_tag(rest, "slot"));

    const end = std.mem.indexOfScalar(u8, rest, '>') orelse {
        return compiler.fail("unterminated <slot>", .{});
    };

    if (std.mem.indexOf(u8, rest[0..end], "name=") != null) {
        return compiler.fail(
            "<slot name> — there are no named slots; what a call site must supply is a " ++
                "prop: {{props.name ?? \"…\"}}",
            .{},
        );
    }

    compiler.position += @intCast(end + 1);

    if (std.mem.startsWith(u8, compiler.source[compiler.position..], "</slot>")) {
        compiler.position += "</slot>".len;
    }

    if (compiler.template.kind != .layout) {
        return compiler.fail("<slot /> belongs in a layout or component, not a page", .{});
    }

    if (compiler.template.reads_request) {
        return compiler.fail(
            "<slot /> — a dynamic island has no children, only a fallback it replaces; " ++
                "what a call site must supply is a prop",
            .{},
        );
    }

    try compiler.push(.slot);
}

/// Parses `text` as markup in the current scope, then resumes the outer text.
pub fn parse_sub(compiler: *Compiler, text: []const u8) Error!void {
    const outer_source = compiler.source;
    const outer_position = compiler.position;

    std.debug.assert(outer_position <= outer_source.len);

    compiler.source = text;
    compiler.position = 0;
    try parse(compiler, null);
    compiler.source = outer_source;
    compiler.position = outer_position;
}

/// Parses into a fresh list, returning it, with the outer list restored.
pub fn sub_list(compiler: *Compiler, text: []const u8) Error![]const Node {
    var list: std.ArrayList(Node) = .empty;
    const outer = compiler.out;

    try compiler.flush();
    compiler.out = &list;
    try parse_sub(compiler, text);
    try compiler.flush();
    compiler.out = outer;

    std.debug.assert(compiler.out == outer);

    return list.items;
}

/// The children of an open component tag through `</Name>`, into a fresh list.
pub fn children_list(compiler: *Compiler, name: []const u8) Error![]const Node {
    std.debug.assert(name.len > 0);

    var list: std.ArrayList(Node) = .empty;
    const outer = compiler.out;

    try compiler.flush();
    compiler.out = &list;
    try parse(compiler, name);
    try compiler.flush();
    compiler.out = outer;

    std.debug.assert(compiler.out == outer);

    return list.items;
}

/// The source between the current position and `</Name>`, the position left past the
/// closing tag. (A component does not nest inside itself.)
pub fn take_children(compiler: *Compiler, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    const closer = try std.fmt.allocPrint(compiler.arena, "</{s}>", .{name});
    const rest = compiler.source[compiler.position..];
    const end = std.mem.indexOf(u8, rest, closer) orelse {
        return compiler.fail("missing {s}", .{closer});
    };
    const source = rest[0..end];

    compiler.position += @intCast(end + closer.len);

    std.debug.assert(compiler.position <= compiler.source.len);

    return source;
}

/// The children of `name`, with whitespace preserved verbatim when the element is one
/// whose whitespace is content.
fn parse_children(compiler: *Compiler, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);

    if (!literal_text(name)) {
        return parse(compiler, name);
    }

    try compiler.flush();
    compiler.literal_depth += 1;
    try parse(compiler, name);
    try compiler.flush();
    compiler.literal_depth -= 1;
    compiler.pending_space = false;
}

fn literal_text(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for ([_][]const u8{ "pre", "textarea", "script", "style" }) |kept| {
        if (std.mem.eql(u8, name, kept)) {
            return true;
        }
    }

    return false;
}

pub const Attr = struct {
    name: []const u8,
    /// The attribute as written, for literals and bare names; null for `={expr}`.
    verbatim: ?[]const u8,
    /// The literal value without quotes.
    literal: ?[]const u8,
    /// The expression text inside `{}`.
    expression: ?[]const u8,
};

/// One `<tag ...>` with its attributes and, unless void or self-closing, its children
/// through the matching close tag.
fn tag(compiler: *Compiler) Error!void {
    const source = compiler.source;
    const start = compiler.position;
    var index = start + 1;

    std.debug.assert(source[start] == '<');

    while (index < source.len and is_tag_char(source[index])) {
        index += 1;
    }

    const name = source[start + 1 .. index];
    compiler.position = index;

    var attributes: std.ArrayList(Attr) = .empty;
    const self_closing = try read_attributes(compiler, name, &attributes);

    if (std.ascii.isUpper(name[0])) {
        return components.component(compiler, name, attributes.items, self_closing);
    }

    try compiler.static("<");
    try compiler.static(name);

    const set_content = try write_attributes(compiler, name, attributes.items);

    try compiler.static(">");

    // Only HTML has void elements: RSS's <link> holds its URL.
    if (is_void(name) and page_types.is_html(page_types.of_template(compiler.template.rel))) {
        return;
    }

    if (set_content) |raw| {
        try write_raw(compiler, raw);
    }

    if (!self_closing) {
        const text_only = @import("javascript/render.zig").text_only(name);

        compiler.text_only_depth += @intFromBool(text_only);
        defer compiler.text_only_depth -= @intFromBool(text_only);

        try parse_children(compiler, name);
    }

    // Everything the head owes the page is written where the app closes it; what
    // that is exactly is the host's to decide.
    if (set_content == null and std.mem.eql(u8, name, "head")) {
        compiler.template.has_head = true;
        try compiler.push(.head_assets);
    }

    if (set_content == null and std.mem.eql(u8, name, "body")) {
        try compiler.push(.body_end);
    }

    try compiler.static("</");
    try compiler.static(name);
    try compiler.static(">");
}

fn is_void(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (void_elements) |void_tag| {
        if (std.mem.eql(u8, name, void_tag)) {
            return true;
        }
    }

    return false;
}

fn is_tag_char(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == ':' or byte == '.' or
        byte == '_';
}

/// The attributes after a tag name, up to `>` or `/>`; whether the tag self-closed.
fn read_attributes(
    compiler: *Compiler,
    name: []const u8,
    attributes: *std.ArrayList(Attr),
) Error!bool {
    std.debug.assert(name.len > 0);

    const source = compiler.source;

    while (true) {
        skip_whitespace(compiler);

        if (compiler.position >= source.len) {
            return compiler.fail("unterminated <{s}>", .{name});
        }

        if (source[compiler.position] == '>') {
            compiler.position += 1;

            return false;
        }

        if (std.mem.startsWith(u8, source[compiler.position..], "/>")) {
            compiler.position += 2;

            return true;
        }

        if (attributes.items.len == attributes_max) {
            return compiler.fail("<{s}> has more than {d} attributes", .{ name, attributes_max });
        }

        try attributes.append(compiler.arena, try read_attribute(compiler, name));
    }
}

fn skip_whitespace(compiler: *Compiler) void {
    const source = compiler.source;

    std.debug.assert(compiler.position <= source.len);

    while (compiler.position < source.len and std.ascii.isWhitespace(source[compiler.position])) {
        compiler.position += 1;
    }
}

fn read_attribute(compiler: *Compiler, name: []const u8) Error!Attr {
    const source = compiler.source;
    const start = compiler.position;

    std.debug.assert(start < source.len);

    while (compiler.position < source.len and is_attribute_char(source[compiler.position])) {
        compiler.position += 1;
    }

    const attr_name = source[start..compiler.position];

    if (attr_name.len == 0) {
        return compiler.fail(
            "malformed attribute in <{s}>: {s}",
            .{ name, compiler.excerpt(source[compiler.position..]) },
        );
    }

    if (compiler.position >= source.len or source[compiler.position] != '=') {
        return .{
            .name = attr_name,
            .verbatim = attr_name,
            .literal = null,
            .expression = null,
        };
    }

    compiler.position += 1;

    if (compiler.position >= source.len) {
        return compiler.fail("unterminated attribute {s}", .{attr_name});
    }

    const quote = source[compiler.position];

    if (quote == '"' or quote == '\'') {
        const end = std.mem.indexOfScalarPos(u8, source, compiler.position + 1, quote) orelse {
            return compiler.fail("unterminated attribute value: {s}", .{attr_name});
        };
        const attr: Attr = .{
            .name = attr_name,
            .verbatim = source[start .. end + 1],
            .literal = source[compiler.position + 1 .. end],
            .expression = null,
        };
        compiler.position = @intCast(end + 1);

        return attr;
    }

    if (quote == '{') {
        const end = try expression.expression_end(compiler, source[compiler.position..], 0);
        const attr: Attr = .{
            .name = attr_name,
            .verbatim = null,
            .literal = null,
            .expression = source[compiler.position + 1 .. compiler.position + end],
        };
        compiler.position += end + 1;

        return attr;
    }

    return compiler.fail("attribute {s} needs a quoted value or {{expression}}", .{attr_name});
}

fn is_attribute_char(byte: u8) bool {
    return !std.ascii.isWhitespace(byte) and byte != '=' and byte != '>' and byte != '/';
}

pub const set_html = "set:html";
pub const set_markdown = "set:markdown";
/// The directives an element takes, as the template features list them (`set:json` is a
/// script's: `json_script.zig`).
pub const directives = [_][]const u8{ set_html, set_markdown };

/// The markup an element's content is set to: `set:html={…}` or `set:markdown={…}`; a
/// script's JSON (`set:json`) is `json_script.zig`'s.
pub const SetContent = struct {
    expression: []const u8,
    kind: ast.RawKind,
};

/// Writes an element's attributes; returns what `set:html` or `set:markdown` sets its
/// content to, when it has one.
fn write_attributes(
    compiler: *Compiler,
    name: []const u8,
    attributes: []const Attr,
) Error!?SetContent {
    std.debug.assert(name.len > 0);
    std.debug.assert(attributes.len <= attributes_max);

    var set_content: ?SetContent = null;

    for (attributes) |attr| {
        const markdown = std.mem.eql(u8, attr.name, set_markdown);

        if (markdown or std.mem.eql(u8, attr.name, set_html)) {
            try compile.use_named(compiler, attr.name);

            if (set_content != null) {
                return compiler.fail("<{s}> sets its content twice", .{name});
            }

            set_content = .{
                .expression = attr.expression orelse {
                    return compiler.fail("{s} takes an {{expression}}", .{attr.name});
                },
                .kind = if (markdown) .markdown else .html,
            };
            continue;
        }

        if (attr.verbatim) |verbatim| {
            try write_literal_attribute(compiler, attr, verbatim);
            continue;
        }

        try attribute_expression(compiler, name, attr.name, attr.expression.?);
    }

    return set_content;
}

/// A literal attribute as written; an `/_app/...` URL is written through the host, which
/// puts it under the app's mount and appends the asset fingerprint, and `class` feeds the
/// stylesheet.
fn write_literal_attribute(compiler: *Compiler, attr: Attr, verbatim: []const u8) Error!void {
    std.debug.assert(verbatim.len > 0);
    std.debug.assert(attr.expression == null);

    if (attr.literal) |value| {
        if (std.mem.startsWith(u8, value, assets_prefix)) {
            if (!generated_asset(compiler, value[assets_prefix.len..])) {
                return compiler.fail("{s}: /_app/ holds only what Publr generates; a file " ++
                    "in public/ is served at its own path under the app's mount", .{value});
            }

            try compiler.static(" ");
            try compiler.static(attr.name);
            try compiler.static("=\"");
            try compiler.push(.{
                .asset = value,
            });
            try compiler.static("\"");

            return;
        }
    }

    if (attr.literal) |value| {
        if (srcset.attribute(attr.name)) {
            return write_literal_srcset(compiler, attr.name, value);
        }

        if (address.url_attribute(attr.name) and root_path(value)) {
            if (stylesheet_input(value)) {
                return compiler.fail("{s}: public/style.css is not a file of its own: Publr " ++
                    "puts it in the app's stylesheet, which every page with a <head> " ++
                    "carries inline. Remove this link, or give the file another name to " ++
                    "serve it as it is", .{value});
            }

            try compiler.static(" ");
            try compiler.static(attr.name);
            const media = std.mem.startsWith(u8, value, "/media/");

            try compiler.static("=\"");
            try compiler.push(if (media) .media_base else .url_base);
            try compiler.static(value);
            try compiler.static("\"");

            return;
        }
    }

    if (std.mem.eql(u8, attr.name, "class")) {
        if (attr.literal) |classes| {
            try collect_classes(compiler, classes);
            try compiler.static(" class=\"");
            try compiler.push(.{
                .classes = classes,
            });
            try compiler.static("\"");

            return;
        }
    }

    try compiler.static(" ");
    try compiler.static(verbatim);
}

/// `/style.css`, under the app's mount: `public/style.css`, which is never served.
fn stylesheet_input(value: []const u8) bool {
    std.debug.assert(value.len > 0);
    std.debug.assert(value[0] == '/');

    const end = std.mem.indexOfAny(u8, value, "?#") orelse value.len;

    return std.mem.eql(u8, value[0..end], "/style.css");
}

/// `/posts`, not `//cdn.example` (another host), `#top` or `https://…`.
/// A literal `srcset`: each candidate's root path under the site's base, a media address
/// under the media base, as a literal `src` is.
fn write_literal_srcset(compiler: *Compiler, name: []const u8, value: []const u8) Error!void {
    std.debug.assert(srcset.attribute(name));
    std.debug.assert(value.len <= 1 << 16);

    var each = srcset.candidates_of(value);

    try compiler.static(" ");
    try compiler.static(name);
    try compiler.static("=\"");

    while (each.next()) |candidate| {
        try compiler.static(candidate.before);

        if (root_path(candidate.url)) {
            const media = std.mem.startsWith(u8, candidate.url, "/media/");

            try compiler.push(if (media) .media_base else .url_base);
        }

        try compiler.static(candidate.url);
        try compiler.static(candidate.after);
    }

    try compiler.static("\"");
}

fn root_path(value: []const u8) bool {
    std.debug.assert(value.len <= 1 << 16);

    return value.len > 0 and value[0] == '/' and (value.len == 1 or value[1] != '/');
}

/// What every app's `/_app/` serves besides what it generates (`adapters/apps/vault.zig`).
pub const core_assets = [_][]const u8{ "vault.js", "vault" };

fn generated_asset(compiler: *const Compiler, url: []const u8) bool {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(compiler.context.options.assets.len <= 1 << 16);

    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];

    if (std.mem.eql(u8, path, compile.stylesheet)) {
        return true;
    }

    // Publr's own for every app: the sealing script and the page opening sealed files.
    for (core_assets) |own| {
        if (std.mem.eql(u8, own, path)) {
            return true;
        }
    }

    for (compiler.context.options.assets) |asset| {
        if (std.mem.eql(u8, asset.path, path)) {
            return true;
        }
    }

    return false;
}

pub fn collect_classes(compiler: *Compiler, classes: []const u8) Error!void {
    std.debug.assert(compiler.template.compiling);

    var tokens = std.mem.tokenizeAny(u8, classes, " \t\r\n");

    while (tokens.next()) |class| {
        try compiler.classes.append(compiler.arena, class);
    }
}

/// The class names the quoted strings in `source` may hold (`'bg-lime-500'`, a template
/// literal's text): candidates for the app's stylesheet, found as Tailwind finds them, so a
/// class a value chooses, or a helper module keeps, is styled like one in a `class` attribute.
/// A word that is no class (`Your`) makes no style.
pub fn collect_quoted_classes(compiler: *Compiler, source: []const u8) Error!void {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(source.len <= std.math.maxInt(u32));

    var index: u32 = 0;

    while (index < source.len) : (index += 1) {
        const quote = source[index];

        if (quote != '\'' and quote != '"' and quote != '`') {
            continue;
        }

        const end = std.mem.indexOfScalarPos(u8, source, index + 1, quote) orelse return;
        var words = std.mem.tokenizeAny(u8, source[index + 1 .. end], " \t\r\n");

        while (words.next()) |word| {
            if (class_like(word)) {
                try compiler.classes.append(compiler.arena, word);
            }
        }

        index = @intCast(end);
    }
}

/// Whether `word` is made only of what a class name holds: `sm:grid-cols-2`, `w-[52px]`,
/// `bg-ink/15`; never a piece of code (`${dot}`, `<li`, `a=b`).
fn class_like(word: []const u8) bool {
    std.debug.assert(word.len > 0);
    std.debug.assert(word.len <= std.math.maxInt(u32));

    if (word.len > 120 or !(std.ascii.isLower(word[0]) or word[0] == '-')) {
        return false;
    }

    for (word) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, "-_:/[]().%#!,", byte) != null;

        if (!allowed) {
            return false;
        }
    }

    return true;
}

/// ` name="..."` on `element` from an expression, as JSX writes one (`ast.Node.attr`).
fn attribute_expression(
    compiler: *Compiler,
    element: []const u8,
    name: []const u8,
    text: []const u8,
) Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(text.len > 0);

    try compiler.push(.{
        .attr = .{
            .name = name,
            .expr = try expression.expression(compiler, text),
            .element = element,
        },
    });
}

/// `set:html={v}` or `set:markdown={v}`: the value written as markup, sanitized; `set:json`,
/// the value as JSON.
pub fn write_raw(compiler: *Compiler, set: SetContent) Error!void {
    std.debug.assert(set.expression.len > 0);

    std.debug.assert(compiler.template.compiling);

    try compiler.push(.{
        .raw = .{
            .expr = try expression.expression(compiler, set.expression),
            .kind = set.kind,
        },
    });
}

pub fn starts_with_tag(text: []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    if (text.len < name.len + 2 or text[0] != '<') {
        return false;
    }

    if (!std.ascii.eqlIgnoreCase(text[1 .. 1 + name.len], name)) {
        return false;
    }

    const after = text[1 + name.len];

    return after == '>' or after == '/' or std.ascii.isWhitespace(after);
}

test "tags are recognised by name and delimiter, case-insensitively" {
    try std.testing.expect(starts_with_tag("<slot />", "slot"));
    try std.testing.expect(starts_with_tag("<SCRIPT>", "script"));
    try std.testing.expect(!starts_with_tag("<slotted>", "slot"));
    try std.testing.expect(!starts_with_tag("slot", "slot"));
    try std.testing.expect(is_void("br"));
    try std.testing.expect(!is_void("div"));
    try std.testing.expect(literal_text("pre"));
    try std.testing.expect(!literal_text("p"));
}
