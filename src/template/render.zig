//! The renderer: walks a compiled template against a context and writes the page. `Ctx`
//! is what the frontmatter reads (the store, the request, the clock, the page's head);
//! it is a parameter so the engine can be tested against a stand-in.

const std = @import("std");
const sanitize = @import("../lib/sanitize.zig");
const markdown = @import("../lib/markdown.zig");
const json_script = @import("json_script.zig");
const ast = @import("ast.zig");
const compile = @import("compile.zig");
const time = @import("../lib/time.zig");
const javascript = @import("javascript/vm.zig");
const address = @import("../model/app/address.zig");
const runtime = @import("runtime");
const imports = @import("imports.zig");
const held_module = @import("held.zig");

const Expr = ast.Expr;
const Node = ast.Node;
const Template = ast.Template;

pub const Error = error{NestingTooDeep};

/// What a root path in a URL attribute goes under: the project's base path, and where
/// media addresses start when a plugin gave that (`address.prefix_of`).
const Bases = struct {
    base: []const u8,
    media: []const u8,
};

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

        pub const Value = union(enum) {
            javascript: javascript.Value,
            string: []const u8,
            opt_string: ?[]const u8,
            int: i64,
            boolean: bool,
            entry: Ctx.Entry,
            collection: []const Ctx.Entry,
            data: Ctx.Data,
            props,
            session: Ctx.Session,
            null,
        };

        const Binding = struct {
            name: []const u8,
            value: Value,
        };

        /// An entry a call site passes, for a prop the component declares as one.
        pub const EntryProp = struct {
            name: []const u8,
            value: Ctx.Entry,
        };

        /// The props of one template render: the call site's values and the children
        /// it rendered.
        pub const Props = struct {
            values: []const Prop = &.{},
            entries: []const EntryProp = &.{},
            children: []const u8 = "",
            javascript: []const JavaScriptProp = &.{},

            fn get(props: Props, name: []const u8) ?[]const u8 {
                std.debug.assert(name.len > 0);

                for (props.values) |prop| {
                    if (std.mem.eql(u8, prop.name, name)) {
                        return prop.value;
                    }
                }

                return null;
            }

            fn get_entry(props: Props, name: []const u8) ?Ctx.Entry {
                std.debug.assert(name.len > 0);

                for (props.entries) |prop| {
                    if (std.mem.eql(u8, prop.name, name)) {
                        return prop.value;
                    }
                }

                return null;
            }
        };

        /// A call site's props, split by what they carry.
        const Split = struct {
            values: []const Prop,
            entries: []const EntryProp,
            javascript: []const JavaScriptProp = &.{},
        };

        templates: []const Template,
        pjsx: []const PjsxRender,
        arena: std.mem.Allocator,
        /// What the app's own URLs start with, `/newsletter` under that path: the islands'
        /// fragments are fetched below it.
        base: []const u8 = "",

        /// One template's evaluation: its locals and props.
        pub const Frame = struct {
            template: *const Template,
            ctx: *const Ctx,
            props: Props,
            /// How deep this render nests, against `compile.nesting_max`.
            depth: u32,
            expression_depth: u32 = 0,
            locals: std.ArrayList(Binding) = .empty,
            execution: *Execution,
            js_scope: ?javascript.Value = null,

            fn lookup(frame: *const Frame, name: []const u8) Value {
                std.debug.assert(name.len > 0);

                var index = frame.locals.items.len;

                while (index > 0) {
                    index -= 1;

                    if (std.mem.eql(u8, frame.locals.items[index].name, name)) {
                        return frame.locals.items[index].value;
                    }
                }

                // The compiler checked every name.
                unreachable;
            }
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
            } else try Bridge.native_props(renderer, &frame, .entries);

            for (page.decls) |decl| {
                if (decl.when) |when| {
                    const holds = truthy(try renderer.eval(&frame, when.condition));

                    if (holds == when.otherwise) {
                        continue;
                    }
                }

                const value = renderer.declare(&frame, decl) catch |err| {
                    if (err != error.Redirect and @hasDecl(Ctx, "report_declaration_error")) {
                        ctx.report_declaration_error(page.rel, decl, err);
                    }

                    return err;
                };

                try frame.locals.append(renderer.arena, .{
                    .name = decl.name,
                    .value = value,
                });
            }

            try renderer.nodes(writer, &frame, page.body);
        }

        fn declare(renderer: *const Self, frame: *Frame, decl: ast.Decl) anyerror!Value {
            const ctx = frame.ctx;

            std.debug.assert(renderer.templates.len > 0);

            std.debug.assert(decl.name.len > 0);
            std.debug.assert(frame.depth < compile.nesting_max);

            return switch (decl.value) {
                .build_now => .{
                    .string = try time.datetime_text(renderer.arena, ctx.build_time()),
                },
                .request_now => .{
                    .string = try time.datetime_text(renderer.arena, ctx.now()),
                },
                .locale => .{
                    .string = ctx.locale(),
                },
                .managed => .{
                    .boolean = ctx.managed(),
                },
                .base => .{
                    .string = ctx.app_base(),
                },
                .base_url => .{
                    .string = ctx.app_url(),
                },
                .session => .{
                    .session = try ctx.session(),
                },
                .visitor => .{
                    .string = ctx.visitor(),
                },
                .header => |name| .{
                    .opt_string = ctx.header(name),
                },
                .cookie => |name| .{
                    .opt_string = ctx.cookie(name),
                },
                .random => |bound| .{
                    .int = ctx.random(bound),
                },
                .money => |access| .{
                    .string = try money(ctx, frame.lookup(access.object), access),
                },
                .media_url => |access| .{
                    .string = try media_url(
                        renderer.arena,
                        ctx,
                        frame.lookup(access.object),
                        access,
                    ),
                },
                .user_field => |path| .{
                    .opt_string = try ctx.user_field(path),
                },
                .call => |operation| .{
                    .entry = try ctx.call(operation),
                },
                .redirect => |target| try renderer.redirect(frame, target),
                .entry => |query| .{
                    .entry = if (query.first) try ctx.first(query.type_id) else try ctx.entry(
                        query.type_id,
                        query.slug orelse ctx.param("slug") orelse "unknown",
                    ),
                },
                .query => |query| .{
                    .collection = try ctx.query(type_id_of(query), .{
                        .limit = query.limit,
                        .offset = query.offset,
                    }),
                },
                .data_text => |access| blk: {
                    const owner = frame.lookup(access.object);
                    const text = owner.entry.data.getText(access.key) orelse access.fallback;

                    break :blk .{
                        .string = text,
                    };
                },
                .data_items => |access| blk: {
                    const owner = frame.lookup(access.object);
                    const items = try owner.entry.data.getItems(renderer.arena, access.key);

                    break :blk .{
                        .collection = items,
                    };
                },
                .references => |access| blk: {
                    const owner = frame.lookup(access.object);
                    const ids = try owner.entry.data.getIds(renderer.arena, access.key);

                    break :blk .{
                        .collection = try ctx.references(ids),
                    };
                },
                .reference => |access| blk: {
                    const owner = frame.lookup(access.object);
                    const ids = try owner.entry.data.getIds(renderer.arena, access.key);

                    break :blk .{
                        .entry = try ctx.reference(ids),
                    };
                },
                .prop_text => |access| .{
                    .string = frame.props.get(access.key) orelse access.fallback,
                },
                // The compiler refuses a call site that leaves an entry prop out.
                .entry_prop => |name| .{
                    .entry = frame.props.get_entry(name) orelse return error.MissingProp,
                },
            };
        }

        /// A redirect the page asks for ends its render: the context keeps the path, the
        /// server answers with it. An empty path is no redirect, and the page renders.
        fn redirect(renderer: *const Self, frame: *Frame, target: Expr) anyerror!Value {
            std.debug.assert(frame.template.kind == .page);
            std.debug.assert(target.type == .string or target.type == .opt_string);

            const path = switch (try renderer.eval(frame, target)) {
                .string => |text| text,
                .opt_string => |text| text orelse "",
                else => unreachable,
            };

            if (path.len > 0) {
                try frame.ctx.redirect(path);

                return error.Redirect;
            }

            return .{
                .string = "",
            };
        }

        fn type_id_of(query: ast.Decl.Query) []const u8 {
            std.debug.assert(query.type_id.len > 0);

            return query.type_id;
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
                .value => |expr| try renderer.write_value(writer, frame, expr),
                .raw => |raw| try renderer.write_raw(writer, frame, raw),
                .attr => |attr| try renderer.write_attr(writer, frame, attr),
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
                .loop => |loop| try renderer.write_loop(writer, frame, loop),
                .cond => |cond| {
                    const chosen = if (truthy(try renderer.eval(frame, cond.condition)))
                        cond.consequent
                    else
                        cond.alternate;

                    try renderer.nested(writer, frame, chosen);
                },
                .slot => try writer.writeAll(frame.props.children),
                .embed => |embed| try renderer.write_embed(writer, frame, embed),
                .island => |use| try renderer.island(writer, frame, use),
                .pjsx => |call| try renderer.write_pjsx(writer, frame, call),
            }
        }

        fn write_raw(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            raw: Node.Raw,
        ) anyerror!void {
            const expr = raw.expr;
            const base = frame.ctx.url_base();

            if (expr.type == .javascript) {
                const value = try Bridge.eval(renderer, frame, expr.node.javascript);
                return Bridge.write_raw(frame.execution.vm.?, writer, value, .{
                    .base = base,
                    .ctx = frame.ctx,
                    .kind = raw.kind,
                });
            }

            std.debug.assert(expr.type == .string or expr.type == .opt_string);

            const text = switch (try renderer.eval(frame, expr)) {
                .string => |present| present,
                .opt_string => |maybe| maybe orelse return,
                else => unreachable,
            };

            if (raw.kind == .json) {
                return json_script.write_string(writer, text);
            }

            const markup = try printed_markup(
                renderer.arena,
                text,
                raw.kind == .markdown,
                base,
                try media_of(frame.ctx, text),
            );

            try writer.writeAll(markup);
        }

        fn write_attr(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            attr: Node.Attr,
        ) anyerror!void {
            std.debug.assert(attr.name.len > 0);

            switch (try renderer.eval(frame, attr.expr)) {
                .javascript => |value| try Bridge.attribute(
                    frame.execution.vm.?,
                    writer,
                    .{
                        .name = attr.name,
                        .base = frame.ctx.url_base(),
                        .ctx = frame.ctx,
                    },
                    value,
                ),
                .boolean => |flag| if (flag) {
                    try writer.writeAll(" ");
                    try writer.writeAll(attr.name);
                },
                .opt_string => |text| if (text) |present| {
                    try renderer.write_text_attr(writer, frame, attr.name, present);
                },
                .string => |text| try renderer.write_text_attr(writer, frame, attr.name, text),
                .int => |number| try writer.print(" {s}=\"{d}\"", .{ attr.name, number }),
                else => unreachable,
            }
        }

        /// ` name="text"`, a `class` by the names the app's sheet styles it by.
        fn write_text_attr(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            name: []const u8,
            text: []const u8,
        ) anyerror!void {
            std.debug.assert(name.len > 0);
            std.debug.assert(renderer.pjsx.len <= 1 << 16);

            if (@hasDecl(Ctx, "write_classes") and std.mem.eql(u8, name, "class")) {
                try writer.writeAll(" class=\"");
                try frame.ctx.write_classes(writer, text);
                return writer.writeByte('"');
            }

            try write_quoted(writer, name, .{
                .base = frame.ctx.url_base(),
                .media = try media_of(frame.ctx, text),
            }, text);
        }

        /// ` name="text"`; a root path in a URL attribute under the base the project is
        /// served at, unless it carries it already.
        fn write_quoted(
            writer: *std.Io.Writer,
            name: []const u8,
            bases: Bases,
            text: []const u8,
        ) anyerror!void {
            std.debug.assert(name.len > 0);
            std.debug.assert(bases.base.len == 0 or bases.base[0] == '/');

            try writer.print(" {s}=\"", .{name});

            if (address.url_attribute(name)) {
                if (address.runs_script(text)) {
                    return writer.writeAll(address.inert ++ "\"");
                }

                try writer.writeAll(address.prefix_of(bases.base, bases.media, text));
            }

            try escape(writer, text);
            try writer.writeAll("\"");
        }

        fn write_loop(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            loop: Node.Loop,
        ) anyerror!void {
            const collection = frame.lookup(loop.collection).collection;
            const locals_before = frame.locals.items.len;

            for (collection) |entry| {
                const binding: Binding = .{
                    .name = loop.param,
                    .value = .{
                        .entry = entry,
                    },
                };

                try frame.locals.append(renderer.arena, binding);
                try renderer.nested(writer, frame, loop.body);
                _ = frame.locals.pop();
            }

            std.debug.assert(frame.locals.items.len == locals_before);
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
                    .entries = props.entries,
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
                .entries = props.entries,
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
                .entries = evaluated.entries,
                .javascript = evaluated.javascript,
            };
            try Bridge.native_props(renderer, &bridge_frame, .json);
            const props = bridge_frame.props;
            const page = try pjsx_page(frame);
            const children = call.children orelse {
                const component = renderer.pjsx[call.component];
                const arena = renderer.arena;

                return component.draw(component.context, writer, arena, props.values, null, page);
            };
            var buffer: std.Io.Writer.Allocating = .init(renderer.arena);

            std.debug.assert(props.entries.len == 0);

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
            var entries: std.ArrayList(EntryProp) = .empty;
            var js_values: std.ArrayList(JavaScriptProp) = .empty;

            for (args) |arg| {
                switch (arg.value) {
                    .literal => |text| try values.append(renderer.arena, .{
                        .name = arg.name,
                        .value = text,
                    }),
                    .expr => |expr| switch (try renderer.eval(frame, expr)) {
                        .javascript => |value| try js_values.append(
                            renderer.arena,
                            .{
                                .name = arg.name,
                                .value = value,
                            },
                        ),
                        .int => |value| try values.append(renderer.arena, .{
                            .name = arg.name,
                            .value = try std.fmt.allocPrint(renderer.arena, "{d}", .{value}),
                            .kind = .number,
                        }),
                        .boolean => |value| try values.append(renderer.arena, .{
                            .name = arg.name,
                            .value = if (value) "true" else "false",
                            .kind = .boolean,
                        }),
                        .string => |text| try values.append(renderer.arena, .{
                            .name = arg.name,
                            .value = text,
                        }),
                        .opt_string => |text| try values.append(renderer.arena, .{
                            .name = arg.name,
                            .value = text,
                        }),
                        .entry => |entry| try entries.append(renderer.arena, .{
                            .name = arg.name,
                            .value = entry,
                        }),
                        else => unreachable,
                    },
                }
            }

            const props_count = values.items.len + entries.items.len + js_values.items.len;
            std.debug.assert(props_count == args.len);

            return .{
                .values = values.items,
                .entries = entries.items,
                .javascript = js_values.items,
            };
        }

        fn write_value(
            renderer: *const Self,
            writer: *std.Io.Writer,
            frame: *Frame,
            expr: Expr,
        ) anyerror!void {
            std.debug.assert(expr.type != .entry);

            switch (try renderer.eval(frame, expr)) {
                .javascript => |value| try Bridge.write(renderer, frame, writer, value),
                .string => |text| try escape(writer, text),
                .opt_string => |text| if (text) |present| {
                    try escape(writer, present);
                },
                .int => |number| try writer.print("{d}", .{number}),
                .boolean => |flag| try writer.writeAll(if (flag) "true" else "false"),
                .null => {},
                else => unreachable,
            }
        }

        /// JavaScript truthiness.
        fn truthy(value: Value) bool {
            return switch (value) {
                .javascript => unreachable,
                .boolean => |flag| flag,
                .opt_string => |text| text != null,
                .int => |number| number != 0,
                .string => |text| text.len != 0,
                .collection => |list| list.len != 0,
                .session => |session| session.email != null,
                .null => false,
                else => unreachable,
            };
        }

        fn eval(renderer: *const Self, frame: *Frame, expr: Expr) anyerror!Value {
            if (frame.expression_depth == compile.nesting_max) {
                return error.NestingTooDeep;
            }

            frame.expression_depth += 1;
            defer frame.expression_depth -= 1;
            std.debug.assert(frame.depth < compile.nesting_max);

            return switch (expr.node) {
                .javascript => |index| .{
                    .javascript = try Bridge.eval(renderer, frame, index),
                },
                .string => |text| .{
                    .string = text,
                },
                .int => |number| .{
                    .int = number,
                },
                .boolean => |flag| .{
                    .boolean = flag,
                },
                .null => .null,
                .local => |name| frame.lookup(name),
                .props => .props,
                .member => |access| renderer.member_value(frame, access),
                .nullish => |binary| renderer.nullish_value(frame, binary),
                .ternary => |choice| renderer.ternary(frame, expr.type, choice),
                .equality => |compare| renderer.equality(frame, compare),
                .relational => |compare| renderer.relational(frame, compare),
                .not => |operand| .{
                    .boolean = !truthy(try renderer.eval(frame, operand.*)),
                },
                .logical => |both| renderer.logical(frame, both),
                .template => |parts| renderer.template_string(frame, parts),
                .words => |words| renderer.words_value(frame, words),
            };
        }

        fn logical(renderer: *const Self, frame: *Frame, both: Expr.Logical) anyerror!Value {
            std.debug.assert(both.left.type != .entry);
            std.debug.assert(both.right.type != .entry);

            const left = truthy(try renderer.eval(frame, both.left.*));
            const settled = if (both.operator == .@"and") !left else left;

            if (settled) {
                return .{
                    .boolean = left,
                };
            }

            return .{
                .boolean = truthy(try renderer.eval(frame, both.right.*)),
            };
        }

        fn nullish_value(renderer: *const Self, frame: *Frame, binary: Expr.Binary) anyerror!Value {
            std.debug.assert(binary.left.type == .opt_string);

            const left = (try renderer.eval(frame, binary.left.*)).opt_string;
            const present = left orelse return renderer.eval(frame, binary.right.*);

            // The chain's type is the right side's: a string ends it, an optional keeps
            // it optional.

            if (binary.right.type == .string) {
                return .{
                    .string = present,
                };
            }

            return .{
                .opt_string = present,
            };
        }

        fn ternary(
            renderer: *const Self,
            frame: *Frame,
            kind: ast.Type,
            choice: Expr.Ternary,
        ) anyerror!Value {
            const chosen = if (truthy(try renderer.eval(frame, choice.condition.*)))
                choice.consequent
            else
                choice.alternate;
            const value = try renderer.eval(frame, chosen.*);

            std.debug.assert(kind != .entry);

            // A branch mixing null with a string is an optional string.

            if (kind != .opt_string) {
                return value;
            }

            return switch (value) {
                .string => |text| .{
                    .opt_string = text,
                },
                .null => .{
                    .opt_string = null,
                },
                else => value,
            };
        }

        fn equality(renderer: *const Self, frame: *Frame, compare: Expr.Equality) anyerror!Value {
            const left = try renderer.eval(frame, compare.left.*);

            std.debug.assert(compare.mode != .null_check or compare.right.type == .null);

            const equal = switch (compare.mode) {
                .null_check => left.opt_string == null,
                .strings => std.mem.eql(
                    u8,
                    left.string,
                    (try renderer.eval(frame, compare.right.*)).string,
                ),
                .ints => left.int == (try renderer.eval(frame, compare.right.*)).int,
                .booleans => left.boolean == (try renderer.eval(frame, compare.right.*)).boolean,
            };

            return .{
                .boolean = equal != compare.negated,
            };
        }

        fn relational(
            renderer: *const Self,
            frame: *Frame,
            compare: Expr.Relational,
        ) anyerror!Value {
            std.debug.assert(compare.left.type == .int);
            std.debug.assert(compare.right.type == .int);

            const left = (try renderer.eval(frame, compare.left.*)).int;
            const right = (try renderer.eval(frame, compare.right.*)).int;

            return .{
                .boolean = switch (compare.operator) {
                    .lt => left < right,
                    .le => left <= right,
                    .gt => left > right,
                    .ge => left >= right,
                },
            };
        }

        /// The message in the page's language, its values filled.
        fn words_value(renderer: *const Self, frame: *Frame, words: Expr.Words) anyerror!Value {
            std.debug.assert(words.id.len > 0);
            std.debug.assert(words.plural.len == 0 or words.count != null);

            const values = try renderer.arena.alloc(runtime.Placeholder, words.values.len);

            for (words.values, values) |given, *value| {
                value.* = .{
                    .name = given.name,
                    .value = try renderer.text_of(try renderer.eval(frame, given.value.*)),
                };
            }

            const counted: ?Value = if (words.count) |count_expr|
                try renderer.eval(frame, count_expr.*)
            else
                null;
            const count: ?f64 = if (counted) |value| switch (value) {
                .int => |number| @floatFromInt(number),
                else => null,
            } else null;
            const translator = if (@hasDecl(Ctx, "language"))
                (try frame.ctx.language()).translator
            else
                null;

            return .{
                .string = try runtime.translate(renderer.arena, translator, .{
                    .domain = imports.domain_of(frame.template.rel),
                    .context = words.context,
                    .id = words.id,
                    .plural = words.plural,
                    .count = count,
                    .values = values,
                }),
            };
        }

        fn text_of(renderer: *const Self, value: Value) ![]const u8 {
            std.debug.assert(renderer.templates.len > 0);

            return switch (value) {
                .string => |text| text,
                .opt_string => |text| text orelse "",
                .int => |number| try std.fmt.allocPrint(renderer.arena, "{d}", .{number}),
                else => "",
            };
        }

        fn template_string(
            renderer: *const Self,
            frame: *Frame,
            parts: []const Expr.TemplatePart,
        ) anyerror!Value {
            std.debug.assert(frame.depth < compile.nesting_max);

            var out: std.Io.Writer.Allocating = .init(renderer.arena);

            for (parts) |part| {
                switch (part) {
                    .text => |text| try out.writer.writeAll(text),
                    .hole => |hole| switch (try renderer.eval(frame, hole.*)) {
                        .string => |text| try out.writer.writeAll(text),
                        .int => |number| try out.writer.print("{d}", .{number}),
                        else => unreachable,
                    },
                }
            }

            return .{
                .string = out.written(),
            };
        }

        fn member_value(renderer: *const Self, frame: *Frame, access: Expr.Member) anyerror!Value {
            const object = try renderer.eval(frame, access.object.*);

            std.debug.assert(frame.depth < compile.nesting_max);

            return switch (access.kind) {
                .entry_title => .{
                    .string = object.entry.title,
                },
                .entry_created_at => .{
                    .string = object.entry.created_at,
                },
                .entry_updated_at => .{
                    .string = object.entry.updated_at,
                },
                .entry_slug => .{
                    .opt_string = object.entry.slug,
                },
                .entry_id => .{
                    .string = object.entry.id,
                },
                .entry_type => .{
                    .string = object.entry.type,
                },
                .entry_data => .{
                    .data = object.entry.data,
                },
                .entry_restricted => .{
                    .boolean = object.entry.restricted,
                },
                .entry_reason => .{
                    .string = object.entry.reason,
                },
                .entry_message => .{
                    .string = object.entry.message,
                },
                .entry_parent => .{
                    .opt_string = object.entry.parent,
                },
                .entry_state => .{
                    .string = object.entry.state,
                },
                .entry_error => .{
                    .string = object.entry.failure,
                },
                .data_text => |key| .{
                    .opt_string = object.data.getText(key),
                },
                .session_email => .{
                    .opt_string = object.session.email,
                },
                .length => switch (object) {
                    .collection => |list| .{
                        .int = @intCast(list.len),
                    },
                    .string => |text| .{
                        .int = @intCast(text.len),
                    },
                    else => unreachable,
                },
                .prop => |name| .{
                    .opt_string = frame.props.get(name),
                },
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

/// A money field as the site writes it, or "" when it holds nothing in that currency.
fn media_url(
    arena: std.mem.Allocator,
    ctx: anytype,
    owner: anytype,
    access: ast.Decl.References,
) ![]const u8 {
    std.debug.assert(access.key.len > 0);
    std.debug.assert(access.object.len > 0);

    if (!@hasDecl(@TypeOf(ctx.*), "media")) {
        return "";
    }

    const id = owner.entry.data.getText(access.key) orelse return "";
    const viewed = try ctx.media(id) orelse return "";
    const File = struct {
        url: []const u8 = "",
    };
    const file = std.json.parseFromSliceLeaky(File, arena, viewed, .{
        .ignore_unknown_fields = true,
    }) catch return "";

    return file.url;
}

fn money(ctx: anytype, owner: anytype, access: ast.Decl.Money) ![]const u8 {
    std.debug.assert(access.key.len > 0);
    std.debug.assert(access.object.len > 0);

    const held = owner.entry.data.getCurrencies(access.key);
    const currency = try ctx.money_code(access.currency, held) orelse return "";
    const amount = owner.entry.data.getAmount(access.key, currency) orelse return "";

    return ctx.money(amount, currency);
}
