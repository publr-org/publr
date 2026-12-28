//! Lowers JSX only; ECMAScript expressions and statements keep their source semantics.
const std = @import("std");
const syntax = @import("pjsx_syntax").template_syntax;
const reads = @import("reads.zig");
const core = @import("../compile.zig");
const ast = @import("../ast.zig");
const markup = @import("../markup.zig");
const json_script = @import("../json_script.zig");
const VM = @import("vm.zig").VM;
const Compiler = core.Compiler;
const Node = syntax.ast.Node;

pub fn frontmatter(compiler: *Compiler, source: []const u8) core.Error!void {
    std.debug.assert(compiler.template.compiling);
    compiler.js_frontmatter = lower(compiler, source) catch |err| return failure(compiler, err);
}

pub fn expression(compiler: *Compiler, source: []const u8) core.Error!ast.Expr {
    std.debug.assert(compiler.template.compiling);

    if (compiler.js_expressions.items.len == 4096) {
        return compiler.fail("too many expressions", .{});
    }

    const wrapped = try std.fmt.allocPrint(compiler.arena, "({s})", .{source});
    const lowered = lower(compiler, wrapped) catch |err| return failure(compiler, err);
    const index: u32 = @intCast(compiler.js_expressions.items.len);
    try compiler.js_expressions.append(compiler.arena, lowered);
    try compiler.js_expression_lines.append(compiler.arena, line_of(compiler, source));
    return .{
        .index = index,
    };
}

fn failure(compiler: *Compiler, err: anyerror) core.Error {
    std.debug.assert(compiler.template.compiling);

    if (err == error.OutOfMemory) {
        return error.OutOfMemory;
    }

    if (compiler.failure.len > 0) {
        return error.Unsupported;
    }

    return compiler.fail("JavaScript syntax: {s}", .{syntax.lastError()});
}

pub fn finish(compiler: *Compiler) core.Error!void {
    std.debug.assert(compiler.template.compiling);
    const template = compiler.template;

    if (template.reads_request and !compiler.context.forced_dynamic(template.rel)) {
        return compiler.fail(
            "{s} reads the dynamic API (Publr.request), so it is dynamic and its name " ++
                "has to say so. Rename it to {s}",
            .{ template.rel, try core.dynamic_name(compiler.arena, template.rel) },
        );
    }

    if (template.reads_request and template.uses_build) {
        return compiler.fail(
            "Template {s} is using the dynamic API (Publr.request), so it renders per " ++
                "request. Read everything through the dynamic API: Publr.request.*, not " ++
                "Publr.build.*",
            .{template.rel},
        );
    }

    try helper_entry(compiler);

    // Nothing to run: no program, and its renders never reach the engine.
    const empty = std.mem.trim(u8, compiler.js_frontmatter, " \t\r\n").len == 0 and
        compiler.js_expressions.items.len == 0 and compiler.js_imports.items.len == 0;

    if (empty) {
        return;
    }

    const is_module = compiler.js_imports.items.len > 0;
    const text = try program_text(compiler, is_module);
    var vm = try VM.on(compiler.context.engine, compiler.arena);
    defer vm.deinit();
    compiler_vm(compiler, &vm);
    template.javascript = vm.compile_kind(text, template.rel, is_module) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return compiler.fail("{s}", .{vm.failure});
    };
    template.javascript_embeds = compiler.js_embeds.items;
    template.javascript_modules = compiler.js_modules.items;
}

/// The record a `[slug]` page is for, when a helper it imports is what reads it
/// (`getPost()`, whose `getEntry({ type: 'post' })` is at the page's slug): noted on the
/// page, which the build makes one file per record of. Helpers that read two types this way
/// say nothing: the page's place in `content/` names its type. A helper's `where` narrows the
/// page's own read too.
fn helper_entry(compiler: *Compiler) core.Error!void {
    const template = compiler.template;

    std.debug.assert(template.compiling);

    const at_slug = std.mem.startsWith(u8, template.rel, "content/") and
        std.mem.endsWith(u8, core.stem_of(template.rel), "[slug]");

    if (!at_slug) {
        return;
    }

    var pending: std.ArrayList(u32) = .empty;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const own = template.entry;
    var entry = own;
    var several = false;

    try pending.appendSlice(compiler.arena, compiler.js_modules.items);

    while (pending.pop()) |index| {
        if ((try seen.getOrPut(compiler.arena, index)).found_existing) {
            continue;
        }

        try compiler.context.compile(index);

        const helper = compiler.context.templates[index];

        try pending.appendSlice(compiler.arena, helper.javascript_modules);

        for (helper.reads.at_slug) |named| {
            const known = entry orelse {
                entry = named;
                continue;
            };

            if (named.where != null) {
                entry = try reads.narrowed(compiler, known, named);
            } else if (own == null and !std.mem.eql(u8, known.type_id, named.type_id)) {
                several = true;
            }
        }
    }

    if (several and entry.?.where == null) {
        return;
    }

    if (entry) |found| {
        template.entry = found;
        template.entry.?.first = false;
    }
}

/// The template's program: its imports, then a function of its props whose body is the
/// frontmatter and which returns a function per expression.
fn program_text(compiler: *Compiler, is_module: bool) core.Error![]const u8 {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(compiler.js_expressions.items.len == compiler.js_expression_lines.items.len);

    var source: std.Io.Writer.Allocating = .init(compiler.arena);
    const out = &source.writer;

    // The program keeps the template's lines, so an error names the line its author sees: the
    // imports and the wrapper stand where the opening `---` is, the frontmatter follows as
    // it is, and each expression starts on the line it is written on.
    for (compiler.js_imports.items) |item| {
        for (item) |byte| {
            try out.writeByte(if (byte == '\n') ' ' else byte);
        }

        try out.writeByte(' ');
    }

    const prefix = if (is_module) "export default function" else "(function";
    try out.print("{s}(props, Publr, $publr) {{ \"use strict\";", .{prefix});

    // With no frontmatter the body starts on the first line, and so does the list.
    var line: u32 = 1;

    if (compiler.js_frontmatter.len > 0) {
        try out.writeByte('\n');
        try out.writeAll(compiler.js_frontmatter);
        try out.writeByte('\n');
        line = 3 + lines_in(compiler.js_frontmatter);
    }

    try out.writeAll(" return [");

    for (compiler.js_expressions.items, compiler.js_expression_lines.items) |item, wanted| {
        while (line < wanted) : (line += 1) {
            try out.writeByte('\n');
        }

        try out.print("() => {s},", .{item});
        line += lines_in(item);
    }

    try out.writeByte('\n');
    try out.writeAll(if (is_module) "];\n}" else "];\n})");

    return source.written();
}

pub fn module(compiler: *Compiler) core.Error!void {
    std.debug.assert(compiler.template.compiling);
    const source = lower(
        compiler,
        compiler.template.source,
    ) catch |err| return failure(compiler, err);
    var vm = try VM.on(compiler.context.engine, compiler.arena);
    defer vm.deinit();
    compiler_vm(compiler, &vm);
    compiler.template.javascript = vm.compile_kind(
        source,
        compiler.template.rel,
        true,
    ) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return compiler.fail("{s}", .{vm.failure});
    };
    compiler.template.javascript_modules = compiler.js_modules.items;
    compiler.template.classes = compiler.classes.items;
    compiler.template.features = compiler.features.items;
    compiler.template.warnings = compiler.warnings.items;
    compiler.template.compiling = false;
    compiler.template.compiled = true;
}

fn compiler_vm(compiler: *Compiler, vm: *VM) void {
    std.debug.assert(compiler.template.compiling);
    vm.host = compiler;
    vm.module_load = module_source;
    vm.module_source = true;
}

fn module_source(userdata: *anyopaque, _: *VM, name: []const u8) anyerror![]const u8 {
    std.debug.assert(name.len > 0);
    const compiler: *Compiler = @ptrCast(@alignCast(userdata));

    for (compiler.context.templates, 0..) |template, index| {
        if (template.kind != .module or !std.mem.eql(u8, template.rel, name)) {
            continue;
        }

        var copy = template;
        copy.compiling = true;
        var helper = compiler.*;
        helper.template = &copy;
        helper.js_modules = .empty;
        helper.js_imports = .empty;

        return lower(&helper, copy.source) catch |err| {
            const context = compiler.context;

            // The page that imports it says only that it did not load: why is the helper's.
            if (err == error.Unsupported and context.failure.len == 0) {
                context.failure = try context.named_failure(@intCast(index), helper.failure);
            }

            return err;
        };
    }

    return error.MissingModule;
}

fn lower(compiler: *Compiler, source: []const u8) anyerror![]const u8 {
    std.debug.assert(compiler.template.compiling);
    const rel = compiler.template.rel;
    const html = compiler.writes_html();
    const stripped = try syntax.dom.stripTypes(compiler.arena, source, rel, .{
        .void_elements = html,
    });
    const tree = try syntax.syntax.parse(compiler.arena, stripped, rel, .{
        .void_elements = html,
    });
    var output: std.Io.Writer.Allocating = .init(compiler.arena);
    var emitter: Emitter = .{
        .compiler = compiler,
        .source = stripped,
        .out = &output.writer,
    };
    try emitter.node(tree);
    return output.written();
}

const Emitter = struct {
    compiler: *Compiler,
    source: []const u8,
    out: *std.Io.Writer,
    depth: u32 = 0,
    cursor: u32 = 0,

    fn node(emitter: *Emitter, value: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);

        if (emitter.depth == core.nesting_max) {
            return emitter.compiler.fail("JavaScript nests too deeply", .{});
        }

        emitter.depth += 1;
        defer emitter.depth -= 1;
        try emitter.inspect(value);

        switch (value.type) {
            .ImportDeclaration => return emitter.import_node(value),
            .ExportAllDeclaration => return emitter.module_import(value),
            .ExportNamedDeclaration => if (value.source != null) {
                return emitter.module_import(value);
            },
            .JSXElement => return emitter.element(value),
            .JSXFragment => {
                if (emitter.compiler.template.kind == .module) {
                    return emitter.compiler.fail("JSX belongs in .publr components", .{});
                }

                return emitter.children(value.children);
            },
            .JSXExpressionContainer => {
                if (value.expression.?.type == .JSXEmptyExpression) {
                    return emitter.out.writeAll("null");
                }

                return emitter.node(value.expression.?);
            },
            .JSXText => {
                const text = emitter.source[value.start..value.end];

                try emitter.out.writeAll("$publr.text(");
                try emitter.quoted(text);

                // Its line breaks kept between the arguments: what follows stays on its line.
                for (0..std.mem.count(u8, text, "\n")) |_| {
                    try emitter.out.writeByte('\n');
                }

                return emitter.out.writeAll(")");
            },
            else => {},
        }

        const saved = emitter.cursor;
        emitter.cursor = value.start;
        try syntax.ast.eachChild(value, emitter, child);
        try emitter.out.writeAll(emitter.source[emitter.cursor..value.end]);
        emitter.cursor = saved;
    }

    fn child(emitter: *Emitter, value: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);

        if (value.start < emitter.cursor) {
            return;
        }

        try emitter.out.writeAll(emitter.source[emitter.cursor..value.start]);
        try emitter.node(value);
        emitter.cursor = value.end;
    }

    fn quoted(emitter: *Emitter, text: []const u8) !void {
        // JSON at the edge: a string literal written into the compiled script's source code.
        try std.json.Stringify.value(text, .{}, emitter.out);
    }

    fn import_node(emitter: *Emitter, value: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);
        const path = value.source.?.value.string;

        if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".ts")) {
            return emitter.module_import(value);
        }

        if (emitter.compiler.template.kind == .module) {
            return emitter.compiler.fail("helper modules import .js or .ts files", .{});
        }

        if (value.specifiers.len != 1 or value.specifiers[0].type != .ImportDefaultSpecifier) {
            return emitter.compiler.fail("template imports take one default component", .{});
        }

        const line = try std.fmt.allocPrint(emitter.compiler.arena, "import {s} from '{s}';", .{
            value.specifiers[0].local.?.name, value.source.?.value.string,
        });
        try @import("../imported.zig").component(emitter.compiler, line);
    }

    fn module_import(emitter: *Emitter, value: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);
        const compiler = emitter.compiler;
        const path = value.source.?.value.string;

        if (!std.mem.startsWith(u8, path, "./") and !std.mem.startsWith(u8, path, "../")) {
            return compiler.fail("helper imports are relative .js or .ts files: {s}", .{path});
        }

        const resolved = try @import("../imports.zig").resolve(
            compiler.arena,
            compiler.template.rel,
            path,
            compiler.context.options.folder,
        );
        var found: ?u32 = null;

        for (compiler.context.templates, 0..) |candidate, index| {
            if (candidate.kind == .module and std.mem.eql(u8, candidate.rel, resolved)) {
                found = @intCast(index);
            }
        }

        const index = found orelse return compiler.fail("missing helper module {s}", .{resolved});
        try compiler.js_modules.append(compiler.arena, index);
        compiler.template.reads_data = true;
        compiler.template.reads.any = true;
        const prefix = emitter.source[value.start..value.source.?.start];
        const suffix = emitter.source[value.source.?.end..value.end];
        // JSON at the edge: a string literal written into the compiled script's source code.
        const path_literal = try std.json.Stringify.valueAlloc(compiler.arena, resolved, .{});
        const statement = try std.fmt.allocPrint(
            compiler.arena,
            "{s}{s}{s}",
            .{ prefix, path_literal, suffix },
        );

        if (compiler.template.kind == .module) {
            try emitter.out.writeAll(statement);
        } else try compiler.js_imports.append(compiler.arena, statement);
    }

    fn inspect(emitter: *Emitter, value: *Node) !void {
        std.debug.assert(emitter.compiler.template.compiling);
        const compiler = emitter.compiler;

        if (value.isIdentifier("Publr")) {
            compiler.template.reads_data = true;
        }

        if (value.type == .Identifier and std.mem.startsWith(u8, value.name, "$publr")) {
            return compiler.fail("$publr is reserved by the template compiler", .{});
        }

        if (value.type == .ImportExpression) {
            return compiler.fail("dynamic imports are not template dependencies", .{});
        }

        try @import("calls.zig").check(compiler, value, emitter.source);

        if (value.type == .CallExpression) {
            try reads.note(compiler, value);
        }

        try emitter.known_function(value);

        if (value.type != .MemberExpression or !value.object.?.isIdentifier("Publr")) {
            return;
        }

        const property = value.property.?;
        const computed_name = if (value.computed) property.stringValue() else null;
        const name = if (value.computed) computed_name orelse "" else property.name;
        compiler.template.reads_data = true;

        for (@import("../expression.zig").words_functions) |words| {
            if (std.mem.eql(u8, name, words)) {
                return;
            }
        }

        if (std.mem.eql(u8, name, "build")) {
            compiler.template.uses_build = true;
        } else if (std.mem.eql(u8, name, "request") or (value.computed and name.len == 0)) {
            // A key computed at render may be `request`: the template reads the request.
            compiler.template.reads_request = true;
        } else {
            return compiler.fail(
                "Publr.* is namespaced by when the answer is known: Publr.build.* or " ++
                    "Publr.request.*, not Publr.{s}",
                .{name},
            );
        }
    }

    /// `Publr.build.<name>` and `Publr.request.<name>` name only what templates have
    /// (`features.zig`): one they lack is refused when the app loads, not read as nothing;
    /// one only a request has is refused on `Publr.build`, saying why; the rest are recorded
    /// as what the app uses.
    fn known_function(emitter: *Emitter, value: *Node) !void {
        std.debug.assert(emitter.compiler.template.compiling);
        std.debug.assert(emitter.depth > 0);

        if (value.type != .MemberExpression or value.computed) {
            return;
        }

        const scope = value.object.?;
        const publr = scope.type == .MemberExpression and !scope.computed and
            scope.object.?.isIdentifier("Publr");

        if (!publr) {
            return;
        }

        const side = scope.property.?.name;
        const request = std.mem.eql(u8, side, "request");

        if (!request and !std.mem.eql(u8, side, "build")) {
            return;
        }

        const compiler = emitter.compiler;
        const name = value.property.?.name;
        const feature = @import("../features.zig").function_named(name) orelse {
            return compiler.fail("Publr.{s}.{s} is not something a template has", .{
                side,
                name,
            });
        };

        if (!request and feature.per_request.len > 0) {
            const called = if (feature.property) "" else "()";

            return compiler.fail("Publr.build.{s}{s} — {s}: Publr.request.{s}{s}", .{
                name,
                called,
                feature.per_request,
                name,
                called,
            });
        }

        const used = try std.fmt.allocPrint(compiler.arena, "Publr.{s}.{s}", .{ side, name });

        try core.use_feature(compiler, used, feature.deprecated);
    }

    fn children(emitter: *Emitter, items: []*Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);
        try emitter.out.writeAll("[");

        for (items) |item| {
            try emitter.node(item);
            try emitter.out.writeAll(",");
        }

        try emitter.out.writeAll("]");
    }

    fn element(emitter: *Emitter, value: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);

        if (emitter.compiler.template.kind == .module) {
            return emitter.compiler.fail("JSX belongs in .publr components", .{});
        }

        const opening = value.opening_element.?;
        const name_node = opening.name_node.?;
        const name = emitter.source[name_node.start..name_node.end];

        if (std.ascii.isUpper(name[0])) {
            const called = try emitter.component(name, opening.attributes, value.children.len > 0);

            switch (called) {
                .template => |index| try emitter.out.print("$publr.component({d},", .{index}),
                .interactive => |index| try emitter.out.print("$publr.interactive({d},", .{index}),
            }
        } else {
            if (std.mem.eql(u8, name, "head")) {
                emitter.compiler.template.has_head = true;
            }

            try emitter.out.writeAll("$publr.element(");
            try emitter.quoted(name);
            try emitter.out.writeAll(",");
        }

        try emitter.out.writeAll("{");

        for (opening.attributes) |attr| {
            try emitter.attribute(attr);
        }

        try emitter.out.writeAll("},");

        if (std.mem.eql(u8, name, "script")) {
            try emitter.script_children(opening.attributes, value.children);
        } else {
            try emitter.children(value.children);
        }

        try emitter.out.writeAll(")");
    }

    /// A script's children: none beside `set:json`, whose value is all it holds.
    fn script_children(
        emitter: *Emitter,
        attributes: []const *Node,
        items: []*Node,
    ) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);

        for (attributes) |attr| {
            if (attr.type == .JSXSpreadAttribute or !emitter.named(attr, json_script.directive)) {
                continue;
            }

            const value = attr.value_node;

            if (value == null or value.?.type != .JSXExpressionContainer) {
                return emitter.compiler.fail("{s} takes an {{expression}}", .{
                    json_script.directive,
                });
            }

            for (items) |item| {
                const text = std.mem.trim(u8, emitter.source[item.start..item.end], " \t\r\n");

                if (text.len > 0) {
                    return emitter.compiler.fail(json_script.content_refused, .{});
                }
            }

            return emitter.out.writeAll("[]");
        }

        return emitter.children(items);
    }

    fn named(emitter: *const Emitter, attr: *const Node, name: []const u8) bool {
        const name_node = attr.name_node.?;

        std.debug.assert(name_node.end <= emitter.source.len);

        return std.mem.eql(u8, emitter.source[name_node.start..name_node.end], name);
    }

    fn attribute(emitter: *Emitter, attr: *Node) anyerror!void {
        std.debug.assert(emitter.compiler.template.compiling);

        if (attr.type == .JSXSpreadAttribute) {
            try emitter.out.writeAll("...");
            try emitter.node(attr.argument.?);
            return emitter.out.writeAll(",");
        }

        const name_node = attr.name_node.?;
        const name = emitter.source[name_node.start..name_node.end];
        const directives = [_][]const u8{
            "island", "dynamic", "dynamic-if", "prerender", "eager", "client:load", "client:idle",
        };

        for (directives) |directive| {
            if (std.mem.eql(u8, name, directive)) {
                return emitter.compiler.fail("place island directives outside computed JSX", .{});
            }
        }

        if (std.mem.startsWith(u8, name, "set:")) {
            try core.use_named(emitter.compiler, name);
        }

        try emitter.quoted(name);
        try emitter.out.writeAll(":");

        if (attr.value_node) |value| {
            if (std.mem.eql(u8, name, "class") and value.type == .Literal and
                value.value == .string)
            {
                try markup.collect_classes(emitter.compiler, value.value.string);
            }

            try emitter.node(value);
        } else {
            try emitter.out.writeAll("true");
        }

        try emitter.out.writeAll(",");
    }

    const Called = union(enum) {
        /// A `.publr` component, by its template index.
        template: u32,
        /// A PJSX component, by its index among the lowered ones.
        interactive: u32,
    };

    fn component(
        emitter: *Emitter,
        name: []const u8,
        attributes: []*Node,
        has_children: bool,
    ) anyerror!Called {
        std.debug.assert(emitter.compiler.template.compiling);
        const compiler = emitter.compiler;

        for (compiler.imports.items) |import| {
            if (!std.mem.eql(u8, import.local, name)) {
                continue;
            }

            if (import.pjsx) |index| {
                try emitter.interactive(name, index, attributes, has_children);

                return .{
                    .interactive = index,
                };
            }

            try compiler.context.compile(import.index);
            const callee = compiler.context.templates[import.index];

            if (callee.kind != .layout or callee.dynamic) {
                return compiler.fail(
                    "<{s}> is drawn per request (an island, or it reads Publr.request), so it " ++
                        "sits in the outer markup, not inside a `{{…}}` expression: move the " ++
                        "markup around it into a component",
                    .{name},
                );
            }

            try compiler.js_embeds.append(compiler.arena, import.index);
            compiler.template.reads_data = compiler.template.reads_data or callee.reads_data;
            compiler.template.has_head = compiler.template.has_head or callee.has_head;
            compiler.template.has_static_islands =
                compiler.template.has_static_islands or callee.has_static_islands;
            compiler.template.has_dynamic_islands =
                compiler.template.has_dynamic_islands or callee.has_dynamic_islands;
            compiler.template.has_interactive =
                compiler.template.has_interactive or callee.has_interactive;
            try @import("../components.zig").note_nested(
                compiler,
                &callee,
                !compiler.template.dynamic,
            );
            return .{
                .template = import.index,
            };
        }

        return compiler.fail("<{s}> is not imported", .{name});
    }

    /// A PJSX component in computed JSX: its props checked against the ones it declares, as
    /// a static call site's are; its values are the expressions' at render.
    fn interactive(
        emitter: *Emitter,
        name: []const u8,
        index: u32,
        attributes: []*Node,
        has_children: bool,
    ) anyerror!void {
        const compiler = emitter.compiler;
        const lowered = compiler.context.options.pjsx[index];

        std.debug.assert(index < compiler.context.options.pjsx.len);
        std.debug.assert(lowered.name.len > 0);

        if (has_children and !lowered.takes_children) {
            return compiler.fail("<{s}> does not render children", .{name});
        }

        for (attributes) |attr| {
            if (attr.type == .JSXSpreadAttribute) {
                return compiler.fail("<{s}> takes named props, not a spread", .{name});
            }

            const name_node = attr.name_node.?;
            const prop = emitter.source[name_node.start..name_node.end];

            for (lowered.props) |declared| {
                if (std.mem.eql(u8, declared.name, prop)) break;
            } else {
                return compiler.fail("<{s}> has no prop {s}", .{ name, prop });
            }

            // A PJSX component spells its class prop `classes`; the JIT has to see it.
            if (std.mem.eql(u8, prop, "classes")) {
                if (attr.value_node) |value| {
                    if (value.type == .Literal and value.value == .string) {
                        try markup.collect_classes(compiler, value.value.string);
                    }
                }
            }
        }

        compiler.template.has_interactive = true;
    }
};

/// The line of the template `text` starts on, counted from 1, when `text` is a part of the
/// template's own source; 0 for text made elsewhere.
fn line_of(compiler: *const Compiler, text: []const u8) u32 {
    const whole = compiler.template.source;
    const start = @intFromPtr(text.ptr);
    const base = @intFromPtr(whole.ptr);

    std.debug.assert(text.len < 1 << 20);

    if (start < base or start > base + whole.len) {
        return 0;
    }

    return 1 + lines_in(whole[0 .. start - base]);
}

fn lines_in(text: []const u8) u32 {
    std.debug.assert(text.len < 1 << 24);

    return @intCast(std.mem.count(u8, text, "\n"));
}
