//! The renderer: walks a compiled template against a context and writes the page. `Ctx`
//! is what the frontmatter reads (the store, the request, the clock, the page's head);
//! it is a parameter so the engine can be tested against a stand-in.

const std = @import("std");
const sanitize = @import("../lib/sanitize.zig");
const markdown = @import("../lib/markdown.zig");
const ast = @import("ast.zig");
const compile = @import("compile.zig");
const javascript = @import("javascript/vm.zig");
const address = @import("../model/app/address.zig");
const held_module = @import("held.zig");

const Expr = ast.Expr;
const Node = ast.Node;
const Template = ast.Template;

pub const Error = error{NestingTooDeep};

/// What `set:html` or `set:markdown` prints, made safe and put under the base path (its
/// media addresses under `media`, when a plugin gave one): the Markdown converted first,
/// then the same sanitizer for both.
pub fn printed_markup(
    arena: std.mem.Allocator,
    text: []const u8,
    is_markdown: bool,
    base: []const u8,
    media: []const u8,
) ![]const u8 {
    std.debug.assert(base.len == 0 or base[0] == '/');

    const html = if (is_markdown) try markdown.to_html(arena, text, .{}) else text;
    const clean = try sanitize.sanitize(arena, html, .content);

    return address.markup_under(arena, base, media, clean);
}

/// Where the context's media addresses start (`media_base` in the apps' context), asked
/// only when `text` holds one; empty for the site's own, and for a context that has no such
/// idea.
pub fn media_of(ctx: anytype, text: []const u8) ![]const u8 {
    const Context = @typeInfo(@TypeOf(ctx)).pointer.child;

    if (!@hasDecl(Context, "media_base") or std.mem.indexOf(u8, text, "/media/") == null) {
        return "";
    }

    const media = try ctx.media_base();

    std.debug.assert(media.len == 0 or media[0] != '/');

    return media;
}

/// Escapes the five HTML-special characters.
pub fn escape(writer: *std.Io.Writer, text: []const u8) !void {
    std.debug.assert(text.len < 1 << 30);

    for (text) |byte| {
        switch (byte) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&#39;"),
            else => try writer.writeByte(byte),
        }
    }
}

/// A prop as a call site supplies it: by name, a string or null. A list or an object the
/// page's script made reaches a component drawn by JavaScript as its JSON (`json`).
pub const Prop = struct {
    name: []const u8,
    value: ?[]const u8,
    kind: enum { string, number, boolean, json } = .string,
};

/// What a PJSX component draws with besides its props: the app's class book
/// (`publr_jit.Book`), and the page's language (`Publr.t`'s catalogue, null for English).
pub const PjsxPage = struct {
    classes: ?*const anyopaque = null,
    translator: ?*const anyopaque = null,
    /// The catalogue as the script the render's engine reads; empty for English.
    catalogue: []const u8 = "",
    /// What the page keeps while it is drawn (a component program's script heap); null
    /// for a component drawn alone.
    held: ?*held_module.Held = null,
};

/// A PJSX component the renderer can call: the lowered module's `render` wrapped to take
/// props by name, or its render as JavaScript (`ui/scripted.zig`), `context` saying which.
pub const PjsxRender = struct {
    context: ?*const anyopaque = null,
    draw: *const fn (
        context: ?*const anyopaque,
        writer: *std.Io.Writer,
        arena: std.mem.Allocator,
        props: []const Prop,
        children: ?[]const u8,
        page: PjsxPage,
    ) anyerror!void,
};

pub fn Renderer(comptime Ctx: type) type {
    return struct {
        const Self = @This();
        const Bridge = @import("javascript/render.zig").Bridge(Self, Ctx);

        pub const Execution = struct {
            templates: []const Template,
            vm: ?*javascript.VM = null,
            entries: std.ArrayList(Ctx.Entry) = .empty,
            held: held_module.Held = .{},
        };
        pub const JavaScriptProp = struct {
            name: []const u8,
            value: javascript.Value,
        };

        /// The props of one template render: the call site's literal values, the values its
        /// expressions gave, and the children it rendered.
        pub const Props = struct {
            values: []const Prop = &.{},
            children: []const u8 = "",
            javascript: []const JavaScriptProp = &.{},
        };

        /// A call site's props, split by what they carry.
        const Split = struct {
            values: []const Prop,
            javascript: []const JavaScriptProp,
        };

        templates: []const Template,
        pjsx: []const PjsxRender,
        arena: std.mem.Allocator,
        /// The program's QuickJS runtime: each render that runs script gets a context on it.
        engine: *const javascript.Engine,
        /// What the app's own URLs start with, `/newsletter` under that path: the islands'
        /// fragments are fetched below it.
        base: []const u8 = "",

        /// One template's render: its props, and its program's scope once it has run.
        pub const Frame = struct {
            template: *const Template,
            ctx: *const Ctx,
            props: Props,
            /// How deep this render nests, against `compile.nesting_max`.
            depth: u32,
            execution: *Execution,
            js_scope: ?javascript.Value = null,
        };

        /// Renders template `index` with `ctx` and `props` into `writer`.
        pub fn render(
            renderer: *const Self,
            writer: *std.Io.Writer,
            index: u32,
            ctx: *const Ctx,
            props: Props,
        ) anyerror!void {
            if (index >= renderer.templates.len) {
                return error.InvalidTemplate;
            }

            var execution: Execution = .{
                .templates = renderer.templates,
            };
            defer if (execution.vm) |vm| vm.deinit();
            defer execution.held.release();
            return renderer.render_at(writer, index, ctx, props, 0, &execution) catch |err| {
                if (execution.vm) |vm| {
                    if (@hasDecl(Ctx, "report_javascript_error") and vm.failure.len > 0) {
                        ctx.report_javascript_error(vm.failure);
                    }
                }

                return err;
            };
        }

        pub fn render_at(
            renderer: *const Self,
            writer: *std.Io.Writer,
            index: u32,
            ctx: *const Ctx,
            props: Props,
            depth: u32,
            execution: *Execution,
        ) anyerror!void {
            const page = &renderer.templates[index];

            std.debug.assert(page.compiled);

            if (depth >= compile.nesting_max) {
                return error.NestingTooDeep;
            }

            if (@hasDecl(Ctx, "record_template")) {
                ctx.record_template(page.rel);
            }

            var frame: Frame = .{
                .template = page,
                .ctx = ctx,
                .props = props,
                .depth = depth,
                .execution = execution,
            };

            if (page.javascript != null) {
                try Bridge.begin(renderer, &frame);
            }

            try renderer.nodes(writer, &frame, page.body);
        }

        fn nodes(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            list: []const Node,
        ) anyerror!void {
            std.debug.assert(frame.depth < compile.nesting_max);

            for (list) |item| {
                try renderer.node(writer, frame, item);
            }
        }

        fn nested(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            list: []const Node,
        ) anyerror!void {
            std.debug.assert(frame.depth < compile.nesting_max);

            if (frame.depth + 1 >= compile.nesting_max) {
                return error.NestingTooDeep;
            }

            frame.depth += 1;
            defer frame.depth -= 1;

            try renderer.nodes(writer, frame, list);
        }

        fn node(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            item: Node,
        ) anyerror!void {
            std.debug.assert(frame.depth < compile.nesting_max);

            switch (item) {
                .text => |text| try writer.writeAll(text),
                .value => |expr| try Bridge.write(
                    renderer,
                    frame,
                    writer,
                    try renderer.eval(frame, expr),
                    expr.text_only,
                ),
                .raw => |raw| try Bridge.write_raw(
                    frame.execution.vm.?,
                    writer,
                    try renderer.eval(frame, raw.expr),
                    .{
                        .base = frame.ctx.url_base(),
                        .ctx = frame.ctx,
                        .kind = raw.kind,
                    },
                ),
                .attr => |attr| try Bridge.attribute(
                    frame.execution.vm.?,
                    writer,
                    .{
                        .name = attr.name,
                        .base = frame.ctx.url_base(),
                        .ctx = frame.ctx,
                        .element = attr.element,
                        .template = frame.template.rel,
                    },
                    try renderer.eval(frame, attr.expr),
                ),
                .asset => |path| try frame.ctx.asset_url(writer, path),
                .url_base => try writer.writeAll(frame.ctx.url_base()),
                .media_base => {
                    const media = try media_of(frame.ctx, "/media/");

                    try writer.writeAll(if (media.len > 0) media else frame.ctx.url_base());
                },
                .classes => |text| if (@hasDecl(Ctx, "write_classes")) {
                    try frame.ctx.write_classes(writer, text);
                } else {
                    try writer.writeAll(text);
                },
                .head_assets => try frame.ctx.head_assets(writer),
                .body_end => try frame.ctx.body_end(writer),
                .slot => try writer.writeAll(frame.props.children),
                .embed => |embed| try renderer.write_embed(writer, frame, embed),
                .island => |use| try renderer.island(writer, frame, use),
                .pjsx => |call| try renderer.write_pjsx(writer, frame, call),
            }
        }

        /// The value an expression gives, from the template's program.
        fn eval(renderer: *const Self, frame: *Frame, expr: Expr) anyerror!javascript.Value {
            std.debug.assert(frame.js_scope != null);
            std.debug.assert(frame.depth < compile.nesting_max);

            return Bridge.eval(renderer, frame, expr.index);
        }

        fn write_embed(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            embed: Node.Embed,
        ) anyerror!void {
            std.debug.assert(embed.callee < renderer.templates.len);

            const props = try renderer.props_of(frame, embed.props);
            const inner = frame.depth + 1;
            const children = embed.children orelse {
                const only: Props = .{
                    .values = props.values,
                    .javascript = props.javascript,
                };

                return renderer.render_at(
                    writer,
                    embed.callee,
                    frame.ctx,
                    only,
                    inner,
                    frame.execution,
                );
            };
            var buffer: std.Io.Writer.Allocating = .init(renderer.arena);

            try renderer.nested(&buffer.writer, frame, children);
            try renderer.render_at(writer, embed.callee, frame.ctx, .{
                .values = props.values,
                .children = buffer.written(),
                .javascript = props.javascript,
            }, inner, frame.execution);
        }

        fn write_pjsx(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            call: Node.Pjsx,
        ) anyerror!void {
            std.debug.assert(call.component < renderer.pjsx.len);

            const evaluated = try renderer.props_of(frame, call.props);
            var bridge_frame = frame.*;
            bridge_frame.props = .{
                .values = evaluated.values,
                .javascript = evaluated.javascript,
            };
            try Bridge.native_props(renderer, &bridge_frame);
            const props = bridge_frame.props;
            const page = try pjsx_page(frame);
            const children = call.children orelse {
                const component = renderer.pjsx[call.component];
                const arena = renderer.arena;

                return component.draw(component.context, writer, arena, props.values, null, page);
            };
            var buffer: std.Io.Writer.Allocating = .init(renderer.arena);

            try renderer.nested(&buffer.writer, frame, children);
            const rendered = buffer.written();

            const component = renderer.pjsx[call.component];
            const values = props.values;

            try component.draw(component.context, writer, renderer.arena, values, rendered, page);
        }

        pub fn pjsx_page(frame: *const Frame) !PjsxPage {
            std.debug.assert(frame.depth < compile.nesting_max);
            std.debug.assert(frame.template.rel.len > 0);

            var page: PjsxPage = .{
                .held = &frame.execution.held,
            };

            if (@hasDecl(Ctx, "class_book")) {
                page.classes = frame.ctx.class_book();
            }

            if (@hasDecl(Ctx, "language")) {
                const language = try frame.ctx.language();

                page.translator = language.translator;
                page.catalogue = language.catalogue;
            }

            return page;
        }

        /// The placeholder for a fragment: a static island is always one, its fallback
        /// (or the build's own render, with `prerender`) inside; a dynamic island is
        /// flattened into a live render and a placeholder otherwise.
        fn island(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            use: Node.Island,
        ) anyerror!void {
            std.debug.assert(use.key.len > 0);
            std.debug.assert(use.callee < renderer.templates.len);

            const props = (try renderer.props_of(frame, use.props)).values;

            if (use.dynamic and frame.ctx.live) {
                const inner = frame.depth + 1;

                const only: Props = .{
                    .values = props,
                };

                return renderer.render_at(
                    writer,
                    use.callee,
                    frame.ctx,
                    only,
                    inner,
                    frame.execution,
                );
            }

            try writer.print("<publr-island src=\"{s}/_islands/{s}\"", .{
                renderer.base,
                use.key,
            });

            if (use.dynamic) {
                try writer.writeAll(" credentials");
            }

            // A letter, then letters, digits or _: checked when the app compiled.

            if (use.condition.len > 0) {
                try writer.print(" if=\"{s}\"", .{use.condition});
            }

            if (use.deferred) {
                try writer.writeAll(" defer");
            }

            if (use.live) {
                try writer.writeAll(" live");
            }

            if (use.prerender) {
                try writer.writeAll(" prerendered>");
                try renderer.prerender(writer, frame, use, props);
            } else {
                try writer.writeAll(">");
                try renderer.nested(writer, frame, use.fallback);
            }

            try writer.writeAll("</publr-island>");
        }

        /// The build's own copy of the fragment: a dynamic island as a visitor nobody
        /// knows; a static island through a context that keeps no `deps`, so the page
        /// does not subscribe to what the island reads.
        fn prerender(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            use: Node.Island,
            props: []const Prop,
        ) anyerror!void {
            std.debug.assert(use.prerender);
            std.debug.assert(use.fallback.len == 0);

            const ctx = if (use.dynamic) frame.ctx.prerender() else frame.ctx.stale();

            try renderer.render_at(
                writer,
                use.callee,
                &ctx,
                .{
                    .values = props,
                },
                frame.depth + 1,
                frame.execution,
            );
        }

        fn props_of(
            renderer: *const Self,
            frame: *Frame,
            args: []const ast.PropArg,
        ) anyerror!Split {
            std.debug.assert(args.len <= compile.props_max);

            var values: std.ArrayList(Prop) = .empty;
            var js_values: std.ArrayList(JavaScriptProp) = .empty;

            for (args) |arg| {
                switch (arg.value) {
                    .literal => |text| try values.append(renderer.arena, .{
                        .name = arg.name,
                        .value = text,
                    }),
                    .expr => |expr| try js_values.append(renderer.arena, .{
                        .name = arg.name,
                        .value = try renderer.eval(frame, expr),
                    }),
                }
            }

            std.debug.assert(values.items.len + js_values.items.len == args.len);

            return .{
                .values = values.items,
                .javascript = js_values.items,
            };
        }
    };
}

test "escape covers the five special characters and nothing else" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try escape(&writer, "<a href=\"x\">&'</a>");
    const expected = "&lt;a href=&quot;x&quot;&gt;&amp;&#39;&lt;/a&gt;";
    try std.testing.expectEqualStrings(expected, writer.buffered());
}
