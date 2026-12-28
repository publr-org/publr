//! JavaScript values cross into the ordinary Zig HTML writer, never raw interpolation.
const std = @import("std");
const engine = @import("vm.zig");
const VM = engine.VM;
const Value = engine.Value;
const api = engine.api;
const escape = @import("../render.zig").escape;
const page_types = @import("../page_types.zig");
const printed_markup = @import("../render.zig").printed_markup;
const media_of = @import("../render.zig").media_of;
const json_script = @import("../json_script.zig");
const address = @import("../../model/app/address.zig");
const srcset = @import("../../model/app/srcset.zig");
const report = @import("../../lib/report.zig");

pub fn Bridge(comptime Renderer: type, comptime Ctx: type) type {
    return struct {
        const Frame = Renderer.Frame;
        const Host = @import("host.zig").Host(Renderer, Ctx);

        pub fn begin(renderer: *const Renderer, frame: *Frame) !void {
            std.debug.assert(frame.template.javascript != null);

            if (frame.execution.vm == null) {
                const vm = try renderer.arena.create(VM);
                vm.* = try VM.on(renderer.engine, renderer.arena);
                frame.execution.vm = vm;
                try vm.start();
            }

            const vm = frame.execution.vm.?;
            const global = api.JS_GetGlobalObject(vm.context);
            defer vm.free(global);
            const helpers = try vm.get(global, "__publr");
            defer vm.free(helpers);
            const publr_api = try vm.get(helpers, "api");
            defer vm.free(publr_api);
            bind(vm, frame);
            const props = try props_object(vm, frame);
            defer vm.free(props);
            try record_modules(frame);
            const function = try vm.factory(frame.template.rel, frame.template.javascript.?);
            defer vm.free(function);
            frame.js_scope = try vm.hold(vm.call(
                function,
                &.{ props, publr_api, helpers },
            ) catch |err|
                return vm.host_error orelse err);
        }

        fn bind(vm: *VM, frame: *Frame) void {
            std.debug.assert(frame.execution.vm == vm);
            vm.host = frame;
            vm.host_call = Host.call;
            vm.module_load = Host.module;
            vm.host_error = null;
        }

        fn record_modules(frame: *Frame) !void {
            std.debug.assert(frame.template.compiled);
            var pending: std.ArrayList(u32) = .empty;
            const vm = frame.execution.vm.?;
            try pending.appendSlice(vm.arena, frame.template.javascript_modules);
            var seen = std.StaticBitSet(512).empty;

            while (pending.pop()) |index| {
                if (seen.isSet(index)) {
                    continue;
                }

                seen.set(index);
                const module_ = frame.execution.templates[index];

                if (@hasDecl(Ctx, "record_template")) {
                    frame.ctx.record_template(module_.rel);
                }

                try pending.appendSlice(vm.arena, module_.javascript_modules);

                if (pending.items.len > 65536) {
                    return error.TooManyModules;
                }
            }
        }

        fn props_object(vm: *VM, frame: *Frame) !Value {
            std.debug.assert(frame.template.compiled);
            const props = try vm.check(api.JS_NewObject(vm.context));
            errdefer vm.free(props);

            for (frame.props.values) |prop| {
                if (prop.value) |text| {
                    const value = switch (prop.kind) {
                        .string => try vm.string(text),
                        .number => api.publr_js_number(
                            vm.context,
                            try std.fmt.parseFloat(f64, text),
                        ),
                        .boolean => api.publr_js_boolean(
                            vm.context,
                            @intFromBool(std.mem.eql(u8, text, "true")),
                        ),
                        .json => try vm.check(api.JS_ParseJSON(
                            vm.context,
                            (try vm.arena.dupeSentinel(u8, text, 0)).ptr,
                            text.len,
                            "publr:prop",
                        )),
                    };
                    try vm.set(props, prop.name, value);
                }
            }

            for (frame.props.javascript) |prop| {
                try vm.set(props, prop.name, vm.dup(prop.value));
            }

            return props;
        }

        pub fn eval(_: *const Renderer, frame: *Frame, index: u32) !Value {
            std.debug.assert(frame.js_scope != null);
            const vm = frame.execution.vm.?;
            const function = try vm.item(frame.js_scope.?, index);
            defer vm.free(function);
            bind(vm, frame);
            return vm.hold(vm.call(function, &.{}) catch |err| return vm.host_error orelse err);
        }

        pub fn write(
            renderer: *const Renderer,
            frame: *Frame,
            writer: *std.Io.Writer,
            value: Value,
            /// Inside an element whose content is only text (`<title>`, `<textarea>`,
            /// `<option>`): an amount is written as its text alone.
            plain: bool,
        ) !void {
            std.debug.assert(frame.execution.vm != null);
            var buffer: std.Io.Writer.Allocating = .init(renderer.arena);
            try write_node(renderer, frame, &buffer, value, 0, plain);
            try writer.writeAll(buffer.written());
        }

        fn write_node(
            renderer: *const Renderer,
            frame: *Frame,
            buffer: *std.Io.Writer.Allocating,
            value: Value,
            depth: u32,
            plain: bool,
        ) anyerror!void {
            std.debug.assert(!api.JS_IsException(value));
            const vm = frame.execution.vm.?;

            if (depth >= 64 or buffer.written().len > engine.output_bytes_max) {
                return error.JavaScriptOutputLimit;
            }

            if (api.JS_IsNull(value) or api.JS_IsUndefined(value) or api.JS_IsBool(value)) {
                return;
            }

            if (api.JS_IsString(value) or api.JS_IsNumber(value)) {
                const borrowed = try vm.borrow(value);
                defer vm.release(borrowed);
                try write_text(frame, &buffer.writer, borrowed);
            } else if (api.JS_IsArray(value)) {
                const size = try vm.length(value);

                for (0..size) |index| {
                    const item = try vm.item(value, @intCast(index));
                    defer vm.free(item);
                    try write_node(renderer, frame, buffer, item, depth + 1, plain);
                }
            } else {
                if (!api.JS_IsObject(value)) {
                    return error.InvalidJavaScriptChild;
                }

                if (!plain and try write_amount(vm, frame, &buffer.writer, value)) {
                    // An amount, written with its value and code on it.
                } else if (try kind_text(vm, value)) |text| {
                    try write_text(frame, &buffer.writer, text);
                } else {
                    try descriptor(renderer, frame, buffer, value, depth + 1, plain);
                }
            }

            if (buffer.written().len > engine.output_bytes_max) {
                return error.JavaScriptOutputLimit;
            }
        }

        /// `money(price)` on an HTML page: its text inside `<data>` holding its value and
        /// currency, `<data value="9.25" data-currency="GBP">£9.25</data>`, so a script on
        /// the page reads the amount without reading its text back. False for anything
        /// else, and on a page of another format, which writes the text alone.
        fn write_amount(vm: *VM, frame: *const Frame, writer: *std.Io.Writer, value: Value) !bool {
            std.debug.assert(api.JS_IsObject(value));

            if (!page_types.is_html(page_types.of_template(frame.template.rel))) {
                return false;
            }

            const found = try vm.helper("amountOf", &.{value});
            defer vm.free(found);

            if (!api.JS_IsObject(found)) {
                return false;
            }

            const text = try kind_text(vm, value) orelse return false;
            const code_value = try vm.get(found, "code");
            defer vm.free(code_value);
            const amount_value = try vm.get(found, "value");
            defer vm.free(amount_value);
            const code = try vm.text(code_value);
            const amount = try vm.text(amount_value);

            try writer.writeAll("<data value=\"");
            try escape(writer, amount);
            try writer.writeAll("\" data-currency=\"");
            try escape(writer, code);
            try writer.writeAll("\">");
            try escape(writer, text);
            try writer.writeAll("</data>");

            return true;
        }

        /// Text in markup is escaped; a page of another format (JSON, plain text, CSV) is
        /// written as its values are, no entity in it.
        fn write_text(frame: *const Frame, writer: *std.Io.Writer, text: []const u8) !void {
            std.debug.assert(text.len < 1 << 30);
            std.debug.assert(frame.template.rel.len > 0);

            if (page_types.is_markup(page_types.of_template(frame.template.rel))) {
                return escape(writer, text);
            }

            try writer.writeAll(text);
        }

        fn descriptor(
            renderer: *const Renderer,
            frame: *Frame,
            buffer: *std.Io.Writer.Allocating,
            value: Value,
            depth: u32,
            plain: bool,
        ) anyerror!void {
            std.debug.assert(api.JS_IsObject(value));
            const vm = frame.execution.vm.?;
            try check_descriptor(vm, value);
            const kind_value = try vm.get(value, "kind");
            defer vm.free(kind_value);
            const kind = try vm.borrow(kind_value);
            defer vm.release(kind);

            if (std.mem.eql(u8, kind, "text")) {
                const text = try vm.get(value, "value");
                defer vm.free(text);
                const borrowed = try vm.borrow(text);
                defer vm.release(borrowed);
                return buffer.writer.writeAll(borrowed);
            }

            const children = try vm.get(value, "children");
            defer vm.free(children);
            const attributes = try vm.get(value, "attributes");
            defer vm.free(attributes);

            if (std.mem.eql(u8, kind, "component")) {
                return component(renderer, frame, buffer, value, attributes, children, depth);
            }

            if (std.mem.eql(u8, kind, "interactive")) {
                return interactive(renderer, frame, buffer, value, attributes, children, depth);
            }

            if (!std.mem.eql(u8, kind, "element")) {
                return error.InvalidJavaScriptChild;
            }

            const name_value = try vm.get(value, "name");
            defer vm.free(name_value);
            const name = try vm.borrow(name_value);
            defer vm.release(name);

            if (!valid_name(name)) {
                return error.InvalidJavaScriptElement;
            }

            if (std.mem.eql(u8, name, "slot")) {
                return buffer.writer.writeAll(frame.props.children);
            }

            try buffer.writer.print("<{s}", .{name});
            try write_attributes(vm, &buffer.writer, attributes, frame.ctx, .{
                .element = name,
                .template = frame.template.rel,
            });
            try buffer.writer.writeAll(">");

            const writes_html = page_types.is_html(page_types.of_template(frame.template.rel));

            if (is_void(name) and writes_html) {
                return;
            }

            if (std.mem.eql(u8, name, "script")) {
                const json = try vm.get(attributes, json_script.directive);
                defer vm.free(json);

                if (!api.JS_IsUndefined(json)) {
                    try write_raw(vm, &buffer.writer, json, .{
                        .base = "",
                        .kind = .json,
                    });

                    return buffer.writer.writeAll("</script>");
                }
            }

            const raw = try vm.get(attributes, "set:html");
            defer vm.free(raw);
            const markdown = try vm.get(attributes, "set:markdown");
            defer vm.free(markdown);
            const set_markdown = !api.JS_IsUndefined(markdown);

            if (set_markdown and !api.JS_IsUndefined(raw)) {
                return error.InvalidRawHTML;
            }

            if (set_markdown or !api.JS_IsUndefined(raw)) {
                try write_raw(vm, &buffer.writer, if (set_markdown) markdown else raw, .{
                    .base = frame.ctx.url_base(),
                    .ctx = frame.ctx,
                    .kind = if (set_markdown) .markdown else .html,
                });
            } else {
                const inner_plain = plain or text_only(name);

                try write_node(renderer, frame, buffer, children, depth, inner_plain);
            }

            if (std.mem.eql(u8, name, "head")) {
                try frame.ctx.head_assets(&buffer.writer);
            } else if (std.mem.eql(u8, name, "body")) {
                try frame.ctx.body_end(&buffer.writer);
            }

            try buffer.writer.print("</{s}>", .{name});
        }

        fn component(
            renderer: *const Renderer,
            frame: *Frame,
            buffer: *std.Io.Writer.Allocating,
            descriptor_: Value,
            attributes: Value,
            children: Value,
            depth: u32,
        ) anyerror!void {
            std.debug.assert(api.JS_IsObject(attributes));
            const vm = frame.execution.vm.?;
            const number = try vm.get(descriptor_, "index");
            defer vm.free(number);
            var index: u32 = 0;

            const status = api.JS_ToUint32(vm.context, &index, number);

            if (status < 0 or index >= renderer.templates.len) {
                return error.InvalidTemplate;
            }

            var props: std.ArrayList(Renderer.JavaScriptProp) = .empty;
            const names = try property_names(vm, attributes);

            for (names) |name| {
                const item = try vm.hold(try vm.get(attributes, name));
                try props.append(renderer.arena, .{
                    .name = name,
                    .value = item,
                });
            }

            var inner: std.Io.Writer.Allocating = .init(renderer.arena);
            try write_node(renderer, frame, &inner, children, depth, false);
            defer bind(vm, frame);
            try renderer.render_at(&buffer.writer, index, frame.ctx, .{
                .javascript = props.items,
                .children = inner.written(),
            }, frame.depth + 1, frame.execution);
        }

        /// A PJSX component in computed JSX, drawn by its own compiled code as a static call
        /// site draws it: its props the expressions' values, objects as their JSON.
        fn interactive(
            renderer: *const Renderer,
            frame: *Frame,
            buffer: *std.Io.Writer.Allocating,
            descriptor_: Value,
            attributes: Value,
            children: Value,
            depth: u32,
        ) anyerror!void {
            std.debug.assert(api.JS_IsObject(attributes));
            const vm = frame.execution.vm.?;
            const number = try vm.get(descriptor_, "index");
            defer vm.free(number);
            var index: u32 = 0;

            const status = api.JS_ToUint32(vm.context, &index, number);

            if (status < 0 or index >= renderer.pjsx.len) {
                return error.InvalidTemplate;
            }

            var props: std.ArrayList(Renderer.JavaScriptProp) = .empty;
            const names = try property_names(vm, attributes);

            for (names) |name| {
                const item = try vm.hold(try vm.get(attributes, name));
                try props.append(renderer.arena, .{
                    .name = name,
                    .value = item,
                });
            }

            var bridge_frame = frame.*;
            bridge_frame.props = .{
                .javascript = props.items,
            };
            try native_props(renderer, &bridge_frame);

            const count_value = try vm.get(children, "length");
            defer vm.free(count_value);
            var count: u32 = 0;

            if (api.JS_ToUint32(vm.context, &count, count_value) < 0) {
                return error.InvalidJavaScriptChild;
            }

            var inner: std.Io.Writer.Allocating = .init(renderer.arena);

            if (count > 0) {
                try write_node(renderer, frame, &inner, children, depth, false);
            }

            const drawn = renderer.pjsx[index];
            const page = try Renderer.pjsx_page(frame);
            const rendered: ?[]const u8 = if (count > 0) inner.written() else null;

            try drawn.draw(
                drawn.context,
                &buffer.writer,
                renderer.arena,
                bridge_frame.props.values,
                rendered,
                page,
            );
        }

        /// The props a PJSX component is drawn with: text as text, a plugin kind's value as its
        /// text, a list or an object as its JSON.
        pub fn native_props(renderer: *const Renderer, frame: *Frame) !void {
            std.debug.assert(frame.template.compiled);

            if (frame.props.javascript.len == 0) {
                return;
            }

            const vm = frame.execution.vm.?;
            var props: std.ArrayList(@import("../render.zig").Prop) = .empty;
            try props.appendSlice(renderer.arena, frame.props.values);

            for (frame.props.javascript) |prop| {
                if (api.JS_IsUndefined(prop.value)) {
                    continue;
                }

                if (api.JS_IsObject(prop.value)) {
                    if (try kind_text(vm, prop.value)) |text| {
                        try props.append(renderer.arena, .{
                            .name = prop.name,
                            .value = text,
                        });
                        continue;
                    }

                    try props.append(renderer.arena, .{
                        .name = prop.name,
                        .value = try json_of(vm, prop.value),
                        .kind = .json,
                    });
                    continue;
                }

                const text = if (api.JS_IsNull(prop.value)) null else try scalar(vm, prop.value);
                try props.append(
                    renderer.arena,
                    .{
                        .name = prop.name,
                        .value = text,
                        .kind = if (api.JS_IsNumber(prop.value))
                            .number
                        else if (api.JS_IsBool(prop.value)) .boolean else .string,
                    },
                );
            }

            frame.props.values = props.items;
        }

        pub const Raw = struct {
            /// The path the project is served under.
            base: []const u8,
            /// Where media addresses start is asked of it (`media_of`); null for the site's.
            ctx: ?*const Ctx = null,
            /// Markup, Markdown, or a script's JSON.
            kind: @import("../ast.zig").RawKind,
        };

        /// A string printed as markup: Markdown converted, sanitized, its root paths under
        /// the base path.
        pub fn write_raw(vm: *VM, writer: *std.Io.Writer, value: Value, raw: Raw) !void {
            std.debug.assert(!api.JS_IsException(value));

            if (api.JS_IsNull(value) or api.JS_IsUndefined(value)) {
                return;
            }

            if (raw.kind == .json) {
                // JSON at the edge: `set:json`, data written into the page for the browser.
                const json = try vm.check(api.JS_JSONStringify(
                    vm.context,
                    value,
                    api.publr_js_undefined(),
                    api.publr_js_undefined(),
                ));
                defer vm.free(json);

                // A value JSON cannot hold (a function, `undefined`) writes nothing.
                if (api.JS_IsUndefined(json)) {
                    return;
                }

                return json_script.write_json(writer, try vm.text(json));
            }

            if (!api.JS_IsString(value)) {
                return error.InvalidRawHTML;
            }

            const text = try vm.text(value);

            const markup = try printed_markup(
                vm.arena,
                text,
                raw.kind == .markdown,
                raw.base,
                if (raw.ctx) |ctx| try media_of(ctx, text) else raw.base,
            );

            try writer.writeAll(markup);
        }

        /// An attribute's name, and the path the project is served under, which a root path
        /// in a URL attribute goes under.
        pub const Named = struct {
            name: []const u8,
            base: []const u8,
            /// The host a `class` is written through, by the names the app's sheet styles
            /// it by.
            ctx: ?*const Ctx = null,
            /// The element it is on, for a message; empty when not known.
            element: []const u8 = "",
            /// The template it is in, for a message; empty when not known.
            template: []const u8 = "",
        };

        pub fn attribute(vm: *VM, writer: *std.Io.Writer, named: Named, value: Value) !void {
            std.debug.assert(!api.JS_IsException(value));
            std.debug.assert(named.base.len == 0 or named.base[0] == '/');

            const name = named.name;

            if (!valid_name(name)) {
                return error.InvalidJavaScriptAttribute;
            }

            if (api.JS_IsNull(value) or api.JS_IsUndefined(value)) {
                return;
            }

            const textual = std.mem.startsWith(u8, name, "aria-") or
                std.mem.startsWith(u8, name, "data-");

            if (api.JS_IsBool(value) and !textual) {
                if (api.JS_ToBool(vm.context, value) == 1) {
                    try writer.print(" {s}", .{name});
                }

                return;
            }

            const text = scalar(vm, value) catch |err| switch (err) {
                error.InvalidJavaScriptScalar => return refused(vm, named, value),
                else => return err,
            };

            if (@hasDecl(Ctx, "write_classes") and std.mem.eql(u8, name, "class")) {
                if (named.ctx) |ctx| {
                    try writer.writeAll(" class=\"");
                    try ctx.write_classes(writer, text);
                    return writer.writeByte('"');
                }
            }

            try writer.print(" {s}=\"", .{name});

            if (srcset.attribute(name)) {
                const media = if (named.ctx) |ctx| try media_of(ctx, text) else named.base;

                try write_srcset(writer, named.base, media, text);
                return writer.writeByte('"');
            }

            if (address.url_attribute(name)) {
                if (address.runs_script(text)) {
                    return writer.writeAll(address.inert ++ "\"");
                }

                const media = if (named.ctx) |ctx| try media_of(ctx, text) else named.base;

                try writer.writeAll(address.prefix_of(named.base, media, text));
            }

            try escape(writer, text);
            try writer.writeByte('"');
        }

        /// Where attributes are written: their element and template, for a message.
        const Place = struct {
            element: []const u8,
            template: []const u8,
        };

        /// A value an attribute cannot hold: said to whoever runs the site, with the fix.
        fn refused(vm: *VM, named: Named, value: Value) error{InvalidJavaScriptScalar} {
            std.debug.assert(named.name.len > 0);
            std.debug.assert(!api.JS_IsException(value));

            const kind = if (api.JS_IsArray(value))
                "a list"
            else if (api.JS_IsFunction(vm.context, value))
                "a function"
            else if (api.JS_IsObject(value))
                "an object"
            else
                "a value that is not text";
            var buffer: [512]u8 = undefined;
            const on = if (named.element.len > 0) " on <" else "";
            const close = if (named.element.len > 0) ">" else "";
            const in = if (named.template.len > 0) " in " else "";
            const message = report.format_bounded(&buffer, "attribute `{s}`{s}{s}{s}{s}{s} got " ++
                "{s}; an attribute holds text, a number or true/false. Write the part you " ++
                "mean (`{{item.title}}`), or text made of it (`{{JSON.stringify(value)}}`); " ++
                "structured data goes in <script type=\"application/ld+json\" " ++
                "set:json={{value}} />", .{
                named.name,
                on,
                named.element,
                close,
                in,
                named.template,
                kind,
            });

            if (@hasDecl(Ctx, "report_javascript_error")) {
                if (named.ctx) |ctx| {
                    ctx.report_javascript_error(message);
                }
            }

            return error.InvalidJavaScriptScalar;
        }

        fn write_attributes(
            vm: *VM,
            writer: *std.Io.Writer,
            attributes: Value,
            ctx: *const Ctx,
            place: Place,
        ) !void {
            std.debug.assert(api.JS_IsObject(attributes));

            const base = ctx.url_base();

            for (try property_names(vm, attributes)) |name| {
                if (std.mem.eql(u8, name, "set:html") or std.mem.eql(u8, name, "set:markdown")) {
                    continue;
                }

                const script = std.mem.eql(u8, place.element, "script");

                if (script and std.mem.eql(u8, name, json_script.directive)) {
                    continue;
                }

                const value = try vm.get(attributes, name);
                defer vm.free(value);
                try attribute(vm, writer, .{
                    .name = name,
                    .base = base,
                    .ctx = ctx,
                    .element = place.element,
                    .template = place.template,
                }, value);
            }
        }
    };
}

/// A `srcset` value escaped, each candidate's root path under `base` (a media address under
/// `media`), as a single address is.
fn write_srcset(
    writer: *std.Io.Writer,
    base: []const u8,
    media: []const u8,
    text: []const u8,
) !void {
    std.debug.assert(base.len == 0 or base[0] == '/');
    std.debug.assert(media.len == 0 or media[media.len - 1] != '/');

    var each = srcset.candidates_of(text);

    while (each.next()) |candidate| {
        try escape(writer, candidate.before);
        try writer.writeAll(address.prefix_of(base, media, candidate.url));
        try escape(writer, candidate.url);
        try escape(writer, candidate.after);
    }
}

fn scalar(vm: *VM, value: Value) ![]const u8 {
    std.debug.assert(!api.JS_IsException(value));

    if (api.JS_IsObject(value)) {
        return try kind_text(vm, value) orelse error.InvalidJavaScriptScalar;
    }

    if (!api.JS_IsString(value) and !api.JS_IsNumber(value) and !api.JS_IsBool(value)) {
        return error.InvalidJavaScriptScalar;
    }

    return vm.text(value);
}

/// A plugin kind's value as the kind's text; null for any other object.
fn kind_text(vm: *VM, value: Value) !?[]const u8 {
    std.debug.assert(api.JS_IsObject(value));
    const text = try vm.helper("textOf", &.{value});
    defer vm.free(text);

    return if (api.JS_IsString(text)) try vm.text(text) else null;
}

fn check_descriptor(vm: *VM, value: Value) !void {
    std.debug.assert(api.JS_IsObject(value));
    const result = try vm.helper("isNode", &.{value});
    defer vm.free(result);

    if (api.JS_ToBool(vm.context, result) != 1) {
        return error.InvalidJavaScriptChild;
    }
}

pub fn property_names(vm: *VM, object: Value) ![]const []const u8 {
    std.debug.assert(api.JS_IsObject(object));
    var table: [*c]api.JSPropertyEnum = null;
    var count: u32 = 0;

    const status = api.JS_GetOwnPropertyNames(
        vm.context,
        &table,
        &count,
        object,
        api.JS_GPN_STRING_MASK | api.JS_GPN_ENUM_ONLY,
    );

    if (status < 0) {
        return error.JavaScript;
    }

    defer api.JS_FreePropertyEnum(vm.context, table, count);

    const names = try vm.arena.alloc([]const u8, count);

    for (names, 0..) |*name, index| {
        const text = api.JS_AtomToCString(vm.context, table[index].atom);

        if (text == null) {
            return error.OutOfMemory;
        }

        defer api.JS_FreeCString(vm.context, text);
        name.* = try vm.arena.dupe(u8, std.mem.span(text));
    }

    return names;
}

fn valid_name(name: []const u8) bool {
    std.debug.assert(name.len <= 1 << 24);

    if (name.len == 0 or name.len > 256) {
        return false;
    }

    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and
            byte != ':' and byte != '.')
        {
            return false;
        }
    }

    return true;
}

/// An element whose content is only text: an element inside shows as its tags (`<title>`,
/// `<textarea>`) or is dropped (`<option>`).
pub fn text_only(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for ([_][]const u8{ "title", "textarea", "option" }) |item| {
        if (std.mem.eql(u8, name, item)) {
            return true;
        }
    }

    return false;
}

fn is_void(name: []const u8) bool {
    std.debug.assert(name.len > 0);
    const names = [_][]const u8{
        "area",  "base", "br",   "col",    "embed", "hr",  "img",
        "input", "link", "meta", "source", "track", "wbr",
    };

    for (names) |item| {
        if (std.mem.eql(u8, name, item)) {
            return true;
        }
    }

    return false;
}

/// A plain object or list as `JSON.stringify` writes it.
fn json_of(vm: *VM, value: Value) ![]const u8 {
    std.debug.assert(api.JS_IsObject(value));

    const text = try vm.check(api.JS_JSONStringify(
        vm.context,
        value,
        api.publr_js_undefined(),
        api.publr_js_undefined(),
    ));
    defer vm.free(text);

    if (!api.JS_IsString(text)) {
        return error.InvalidJavaScriptProp;
    }

    return vm.text(text);
}
