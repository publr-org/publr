//! Every script data read goes through the same context as native templates.
const std = @import("std");
const routes = @import("../routes.zig");
const engine = @import("vm.zig");
const VM = engine.VM;
const Value = engine.Value;
const api = engine.api;
const property_names = @import("render.zig").property_names;
const currency_model = @import("../../model/currency.zig");
const money_model = @import("../../model/money.zig");

pub fn Host(comptime Renderer: type, comptime Ctx: type) type {
    return struct {
        const Frame = Renderer.Frame;

        pub fn module(userdata: *anyopaque, _: *VM, name: []const u8) ![]const u8 {
            std.debug.assert(name.len > 0);
            const frame: *Frame = @ptrCast(@alignCast(userdata));

            for (frame.execution.templates) |template| {
                if (template.kind == .module and std.mem.eql(u8, template.rel, name)) {
                    return template.javascript.?;
                }
            }

            return error.MissingModule;
        }

        pub fn call(userdata: *anyopaque, vm: *VM, name: []const u8, args: Value) anyerror!Value {
            std.debug.assert(api.JS_IsArray(args));
            const frame: *Frame = @ptrCast(@alignCast(userdata));
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse return error.InvalidPublrCall;
            const request = std.mem.eql(u8, name[0..dot], "request");

            const method = name[dot + 1 ..];

            if (request and !frame.template.dynamic) {
                return static_request(vm, frame, method);
            }

            if (std.mem.eql(u8, method, "getEntry")) {
                return get_entry(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "getCollection")) {
                return get_collection(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "settings")) {
                return settings_values(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "getReferences")) {
                return references(vm, frame, args, false);
            }

            if (std.mem.eql(u8, method, "getReference")) {
                return references(vm, frame, args, true);
            }

            if (std.mem.eql(u8, method, "money")) {
                return money(vm, frame.ctx, args);
            }

            if (std.mem.eql(u8, method, "get") or std.mem.eql(u8, method, "findOne")) {
                return one_record(vm, frame, method, args);
            }

            if (std.mem.eql(u8, method, "find")) {
                return found_records(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "query")) {
                return queried(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "media")) {
                return viewed(vm, frame, args);
            }

            if (std.mem.eql(u8, method, "t")) {
                return @import("translate.zig").translated(vm, frame.ctx, frame.template.rel, args);
            }

            if (try site_value(vm, frame, method, args)) |value| {
                return value;
            }

            if (std.mem.eql(u8, method, "languages")) {
                return json(vm, try frame.ctx.languages());
            }

            // `Date`'s now: the build's for a template built ahead, the request's for a
            // dynamic one.
            if (std.mem.eql(u8, name, "clock.now")) {
                const dynamic = frame.template.dynamic;
                const stamp = if (dynamic) frame.ctx.now() else frame.ctx.build_time();
                return api.publr_js_number(vm.context, @floatFromInt(stamp));
            }

            if (!request) {
                return error.RequestOnlyAPI;
            }

            return request_call(vm, frame, method, args);
        }

        /// `Publr.request` reached from a template built ahead by a way the compiler does not
        /// follow (a helper, an alias): refused, saying which template and what to do.
        fn static_request(vm: *VM, frame: *Frame, method: []const u8) anyerror {
            std.debug.assert(!frame.template.dynamic);

            if (@hasDecl(Ctx, "report_javascript_error")) {
                const rel = frame.template.rel;

                frame.ctx.report_javascript_error(try std.fmt.allocPrint(
                    vm.arena,
                    "{s} is built ahead, and Publr.request.{s} is only known per request: " ++
                        "read it through Publr.build, or rename the template to end in " ++
                        ".dynamic.publr",
                    .{ rel, method },
                ));
            }

            return error.StaticRequestAccess;
        }

        /// What the page knows of where it runs: its language, who runs the site, and where
        /// the app's links start, and a moment on its clock (`date`). Null for any other method.
        fn site_value(vm: *VM, frame: *Frame, method: []const u8, args: Value) !?Value {
            std.debug.assert(method.len > 0);
            std.debug.assert(std.mem.indexOfScalar(u8, method, '.') == null);

            if (std.mem.eql(u8, method, "date")) {
                return try @import("date.zig").dated(vm, frame.ctx, frame.template.rel, args);
            }

            if (std.mem.eql(u8, method, "locale")) {
                return try vm.string(frame.ctx.locale());
            }

            if (std.mem.eql(u8, method, "managed")) {
                return api.publr_js_boolean(vm.context, @intFromBool(frame.ctx.managed()));
            }

            if (std.mem.eql(u8, method, "base")) {
                return try vm.string(frame.ctx.app_base());
            }

            if (std.mem.eql(u8, method, "baseUrl")) {
                return try vm.string(frame.ctx.app_url());
            }

            return null;
        }

        fn request_call(vm: *VM, frame: *Frame, method: []const u8, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));
            const ctx = frame.ctx;

            if (std.mem.eql(u8, method, "session")) {
                const session = try ctx.session();

                if (session.email == null) {
                    return api.publr_js_null();
                }

                const object = try vm.check(api.JS_NewObject(vm.context));
                try vm.set(object, "email", try vm.string(session.email.?));
                return object;
            }

            if (std.mem.eql(u8, method, "visitor")) {
                return try vm.string(ctx.visitor());
            }

            const first = try vm.item(args, 0);
            defer vm.free(first);

            const text = try string(vm, first);

            if (std.mem.eql(u8, method, "header")) {
                return optional(vm, ctx.header(text));
            }

            if (std.mem.eql(u8, method, "cookie")) {
                return optional(vm, ctx.cookie(text));
            }

            if (std.mem.eql(u8, method, "param")) {
                return optional(vm, try ctx.query_param(text));
            }

            if (std.mem.eql(u8, method, "userField")) {
                return optional(vm, try ctx.user_field(text));
            }

            // The input as the script handed it over, read part by part.
            if (std.mem.eql(u8, method, "call")) {
                const given = try vm.item(args, 1);
                defer vm.free(given);

                return answer(vm, try ctx.call_with(text, try walked(vm, given, 0)));
            }

            if (std.mem.eql(u8, method, "redirect")) {
                if (frame.template.kind != .page) {
                    return error.ComponentRedirect;
                }

                if (text.len > 0) {
                    try ctx.redirect(text);
                    return error.Redirect;
                }

                return api.publr_js_undefined();
            }

            return error.InvalidPublrCall;
        }

        fn get_entry(vm: *VM, frame: *Frame, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));
            const options = try vm.item(args, 0);
            defer vm.free(options);
            const type_name = try option_string(vm, options, "type");
            const slug = try option_string(vm, options, "slug");
            const type_id = type_name orelse try inferred_type(frame.template.rel);
            const at_slug = std.mem.indexOf(u8, frame.template.rel, "[slug]") != null;

            if (!at_slug and slug == null and type_name == null) {
                return error.MissingEntryRoute;
            }

            const first = !at_slug and slug == null;
            const wanted = slug orelse frame.ctx.param("slug") orelse "unknown";
            const found = if (first)
                frame.ctx.first(type_id)
            else
                frame.ctx.entry(type_id, wanted);
            const record = found catch |err| {
                if (err == error.EntryNotFound and @hasDecl(Ctx, "report_missing_entry")) {
                    frame.ctx.report_missing_entry(
                        frame.template.rel,
                        type_id,
                        if (first) null else wanted,
                    );
                }

                return err;
            };

            return entry(vm, frame, record);
        }

        /// `settings(name)`: the set's values as one object, its fields by name; an empty
        /// object before anything is saved.
        fn settings_values(vm: *VM, frame: *Frame, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));

            const name_value = try vm.item(args, 0);
            defer vm.free(name_value);
            const name = try string(vm, name_value);

            if (name.len == 0) {
                return error.SettingsNeedsAName;
            }

            const found = try frame.ctx.settings(name) orelse {
                return vm.check(api.JS_NewObject(vm.context));
            };

            const object = try data_value(vm, frame, found.data, 1);
            errdefer vm.free(object);

            // Kept like a record's, so `getReference(site, 'logo')` follows its references.
            try kept(vm, frame, object, found);

            return object;
        }

        /// `get(type, id)`: the live record by id when it is of that type; `findOne(type, field,
        /// value)`: the one whose field holds the value. Null for none; two for findOne fail.
        fn one_record(vm: *VM, frame: *Frame, method: []const u8, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));
            std.debug.assert(method.len > 0);

            const type_value = try vm.item(args, 0);
            defer vm.free(type_value);
            const second = try vm.item(args, 1);
            defer vm.free(second);
            const type_id = try string(vm, type_value);

            if (std.mem.eql(u8, method, "get")) {
                const got = try frame.ctx.get_record(type_id, try string(vm, second)) orelse {
                    return api.publr_js_null();
                };

                return entry(vm, frame, got);
            }

            const third = try vm.item(args, 2);
            defer vm.free(third);
            const field = try string(vm, second);
            const wanted = try string(vm, third);
            const listed = try frame.ctx.find_records(type_id, field, wanted, 2, 0);

            if (listed.len > 1) {
                return error.FindOneFoundTwo;
            }

            return if (listed.len == 0) api.publr_js_null() else entry(vm, frame, listed[0]);
        }

        /// `find(type, { field: value }, { limit, offset })`: live records, newest first; `where`
        /// names at most one field, matched by equality.
        fn found_records(vm: *VM, frame: *Frame, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));
            std.debug.assert(frame.template.rel.len > 0);

            const type_value = try vm.item(args, 0);
            defer vm.free(type_value);
            const where_value = try vm.item(args, 1);
            defer vm.free(where_value);
            const page_value = try vm.item(args, 2);
            defer vm.free(page_value);
            const where = try parsed(vm, where_value);
            const page = try parsed(vm, page_value);

            if (where != .object or where.object.count() > 1 or page != .object) {
                return error.FindTakesOneField;
            }

            var field: []const u8 = "";
            var wanted: []const u8 = "";

            if (where.object.count() == 1) {
                field = where.object.keys()[0];
                wanted = try scalar_text(vm.arena, where.object.values()[0]);
            }

            const limit = number_of(page, "limit") orelse 50;
            const offset = number_of(page, "offset") orelse 0;
            const type_id = try string(vm, type_value);
            const listed = try frame.ctx.find_records(type_id, field, wanted, limit, offset);
            return collection(vm, frame, listed);
        }

        fn get_collection(vm: *VM, frame: *Frame, args: Value) !Value {
            std.debug.assert(api.JS_IsArray(args));
            const options = try vm.item(args, 0);
            defer vm.free(options);
            const type_id = try option_string(vm, options, "type") orelse
                try inferred_type(frame.template.rel);
            const values = try frame.ctx.query(type_id, .{
                .limit = try option_number(vm, options, "limit"),
                .offset = try option_number(vm, options, "offset"),
            });
            return collection(vm, frame, values);
        }

        fn references(vm: *VM, frame: *Frame, args: Value, one: bool) !Value {
            std.debug.assert(api.JS_IsArray(args));
            const object = try vm.item(args, 0);
            defer vm.free(object);
            const field = try vm.item(args, 1);
            defer vm.free(field);
            const index_value = try vm.get(object, "__publr_entry");
            defer vm.free(index_value);
            var index: u32 = 0;

            const status = api.JS_ToUint32(vm.context, &index, index_value);

            if (!api.JS_IsNumber(index_value) or status < 0) {
                return error.InvalidEntry;
            }

            if (index >= frame.execution.entries.items.len) {
                return error.InvalidEntry;
            }

            const owner = frame.execution.entries.items[index];
            const ids = try owner.data.getIds(vm.arena, try string(vm, field));

            if (one) {
                return entry(vm, frame, try frame.ctx.reference(ids));
            }

            return collection(vm, frame, try frame.ctx.references(ids));
        }

        pub fn entry(vm: *VM, frame: *Frame, value: Ctx.Entry) !Value {
            return entry_at(vm, frame, value, 0);
        }

        /// A record as a query answers it: its fields, then `_id`, `_type`, `_createdAt` and
        /// `_updatedAt`, a term's `parent`. One the reader may not read keeps its place as
        /// `{ _type, _restricted: true, _reason, _message }`, with no id and no field. A
        /// handle no one sees (not enumerable, not in its JSON) leads back to the record, for
        /// `getReferences` and the props a component is given.
        fn entry_at(vm: *VM, frame: *Frame, value: Ctx.Entry, depth: u32) anyerror!Value {
            std.debug.assert(frame.template.compiled);

            if (depth >= 64) {
                return error.EntryNestingLimit;
            }

            if (frame.execution.entries.items.len == 65536) {
                return error.TooManyEntries;
            }

            const object = if (value.restricted)
                try vm.check(api.JS_NewObject(vm.context))
            else
                try data_value(vm, frame, value.data, depth + 1);
            errdefer vm.free(object);

            try vm.set(object, "_type", try vm.string(value.type));

            if (value.restricted) {
                try vm.set(object, "_restricted", api.publr_js_boolean(vm.context, 1));
                try vm.set(object, "_reason", try vm.string(value.reason));
                try vm.set(object, "_message", try vm.string(value.message));
            } else {
                try vm.set(object, "_id", try vm.string(value.id));
                try vm.set(object, "_createdAt", try vm.string(value.created_at));
                try vm.set(object, "_updatedAt", try vm.string(value.updated_at));
            }

            if (value.parent) |parent| {
                try vm.set(object, "parent", try vm.string(parent));
            }

            try kept(vm, frame, object, value);
            return object;
        }

        /// The handle no one sees (not enumerable, not in its JSON) that leads `object` back to
        /// the record it was read from, for `getReferences` and a component's props.
        fn kept(vm: *VM, frame: *Frame, object: Value, value: Ctx.Entry) !void {
            std.debug.assert(api.JS_IsObject(object));

            if (frame.execution.entries.items.len == 65536) {
                return error.TooManyEntries;
            }

            const handle = api.publr_js_number(
                vm.context,
                @floatFromInt(frame.execution.entries.items.len),
            );

            if (api.JS_DefinePropertyValueStr(
                vm.context,
                object,
                "__publr_entry",
                handle,
                api.JS_PROP_CONFIGURABLE,
            ) < 0) {
                return error.JavaScript;
            }

            try frame.execution.entries.append(vm.arena, value);
        }

        fn data_value(vm: *VM, frame: *Frame, data: Ctx.Data, depth: u32) anyerror!Value {
            const document = try data.javascript_value(vm.arena);
            std.debug.assert(document == .object);
            // Built field by field: a repeater's rows once, as rows, never first as plain
            // values to be replaced.
            const object = try vm.check(api.JS_NewObject(vm.context));
            errdefer vm.free(object);
            var fields = document.object.iterator();

            while (fields.next()) |field| {
                const value = field.value_ptr.*;
                const has_rows = value == .array and for (value.array.items) |item| {
                    if (item == .object) break true;
                } else false;

                if (has_rows) {
                    const rows = try data.getItems(vm.arena, field.key_ptr.*);
                    try vm.set(object, field.key_ptr.*, try rows_at(vm, frame, rows, depth));
                } else {
                    try vm.set(object, field.key_ptr.*, try built(vm, value, 0));
                }
            }

            if (@hasDecl(Ctx.Data, "getKindText")) {
                try kind_values(vm, data, document, object);
            }

            return object;
        }

        /// A repeater's rows, each its fields (`row.heading`), as a query answers them: a row is
        /// no record, so it has no `_id` and no handle.
        fn rows_at(vm: *VM, frame: *Frame, rows: []const Ctx.Entry, depth: u32) anyerror!Value {
            std.debug.assert(rows.len <= 65536);

            if (depth >= 64) {
                return error.EntryNestingLimit;
            }

            const array = try vm.check(api.JS_NewArray(vm.context));
            errdefer vm.free(array);

            for (rows, 0..) |row, index| {
                const object = try data_value(vm, frame, row.data, depth + 1);

                if (api.JS_SetPropertyUint32(vm.context, array, @intCast(index), object) < 0) {
                    return error.JavaScript;
                }
            }

            return array;
        }

        /// Each field of a plugin's kind as its value, printing as the kind's text.
        fn kind_values(vm: *VM, data: Ctx.Data, document: std.json.Value, object: Value) !void {
            std.debug.assert(document == .object);
            var fields = document.object.iterator();

            while (fields.next()) |field| {
                const text = data.getKindText(field.key_ptr.*) orelse continue;
                const value = try json(vm, field.value_ptr.*);
                defer vm.free(value);
                const words = try vm.string(text);
                defer vm.free(words);

                try vm.set(object, field.key_ptr.*, try vm.helper("texted", &.{ value, words }));
            }
        }

        /// A `call` as the page reads it: `{ state, data, error }`. `state` is `answered`
        /// (`data` the answer, plain JSON as returned; its lists are not records), `pending`
        /// (a job asked, not answered yet; `data` empty) or `failed` (`error` says why).
        fn answer(vm: *VM, value: Ctx.Entry) !Value {
            const object = try vm.check(api.JS_NewObject(vm.context));
            errdefer vm.free(object);
            const document = try value.data.javascript_value(vm.arena);

            std.debug.assert(document == .object);

            try vm.set(object, "state", try vm.string(value.state));
            try vm.set(object, "data", try json(vm, document));
            try vm.set(object, "error", try vm.string(value.failure));

            return object;
        }

        fn collection(vm: *VM, frame: *Frame, values: []const Ctx.Entry) !Value {
            return collection_at(vm, frame, values, 0);
        }

        fn collection_at(vm: *VM, frame: *Frame, values: []const Ctx.Entry, depth: u32) !Value {
            std.debug.assert(frame.template.compiled);

            if (values.len > 65536) {
                return error.TooManyEntries;
            }

            const array = try vm.check(api.JS_NewArray(vm.context));
            errdefer vm.free(array);

            for (values, 0..) |value, index| {
                if (api.JS_SetPropertyUint32(
                    vm.context,
                    array,
                    @intCast(index),
                    try entry_at(vm, frame, value, depth),
                ) < 0) {
                    return error.JavaScript;
                }
            }

            return array;
        }
    };
}

/// `value` as the engine's own value, built part by part: no JSON written for the engine to
/// parse back.
fn json(vm: *VM, value: std.json.Value) !Value {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    return built(vm, value, 0);
}

fn built(vm: *VM, value: std.json.Value, depth: u32) anyerror!Value {
    std.debug.assert(depth <= 65);

    if (depth > 64) {
        return error.EntryNestingLimit;
    }

    switch (value) {
        .null => return api.publr_js_null(),
        .bool => |yes| return api.publr_js_boolean(vm.context, @intFromBool(yes)),
        .integer => |number| return api.publr_js_number(vm.context, @floatFromInt(number)),
        .float => |number| return api.publr_js_number(vm.context, number),
        .number_string => |digits| {
            // Dropped error: digits that do not read as a number are NaN, as JavaScript reads them.
            const number = std.fmt.parseFloat(f64, digits) catch std.math.nan(f64);

            return api.publr_js_number(vm.context, number);
        },
        .string => |text| return vm.string(text),
        .array => |list| {
            const array = try vm.check(api.JS_NewArray(vm.context));
            errdefer vm.free(array);

            for (list.items, 0..) |one, index| {
                const made = try built(vm, one, depth + 1);

                if (api.JS_SetPropertyUint32(vm.context, array, @intCast(index), made) < 0) {
                    return error.JavaScript;
                }
            }

            return array;
        },
        .object => |map| {
            const object = try vm.check(api.JS_NewObject(vm.context));
            errdefer vm.free(object);
            var entries = map.iterator();

            while (entries.next()) |entry| {
                try vm.set(object, entry.key_ptr.*, try built(vm, entry.value_ptr.*, depth + 1));
            }

            return object;
        },
    }
}

/// `query(groq, params)`: the answer as plain data, the parameters as the script handed
/// them over.
fn queried(vm: *VM, frame: anytype, args: Value) !Value {
    std.debug.assert(api.JS_IsArray(args));

    const text_value = try vm.item(args, 0);
    defer vm.free(text_value);
    const given = try vm.item(args, 1);
    defer vm.free(given);
    const text = try string(vm, text_value);
    const params = try walked(vm, given, 0);

    return json(vm, try frame.ctx.run_query(text, params));
}

/// `media(id)`: the file a media field names, or null.
fn viewed(vm: *VM, frame: anytype, args: Value) !Value {
    std.debug.assert(api.JS_IsArray(args));

    const id_value = try vm.item(args, 0);
    defer vm.free(id_value);

    if (!api.JS_IsString(id_value)) {
        return api.publr_js_null();
    }

    const found = try frame.ctx.media(try string(vm, id_value)) orelse return api.publr_js_null();

    return json(vm, found);
}

fn optional(vm: *VM, text: ?[]const u8) !Value {
    return if (text) |present| vm.string(present) else api.publr_js_null();
}

fn string(vm: *VM, value: Value) ![]const u8 {
    std.debug.assert(!api.JS_IsException(value));

    if (!api.JS_IsString(value)) {
        return error.ExpectedString;
    }

    return vm.text(value);
}

fn option_string(vm: *VM, object: Value, key: []const u8) !?[]const u8 {
    std.debug.assert(key.len > 0);

    if (api.JS_IsUndefined(object)) {
        return null;
    }

    if (!api.JS_IsObject(object) or api.JS_IsNull(object)) {
        return error.ExpectedOptions;
    }

    const value = try vm.get(object, key);
    defer vm.free(value);

    if (api.JS_IsUndefined(value)) {
        return null;
    }

    return try string(vm, value);
}

fn option_number(vm: *VM, object: Value, key: []const u8) !?u32 {
    std.debug.assert(key.len > 0);

    if (api.JS_IsUndefined(object)) {
        return null;
    }

    const value = try vm.get(object, key);
    defer vm.free(value);

    if (api.JS_IsUndefined(value)) {
        return null;
    }

    var number: f64 = 0;

    if (!api.JS_IsNumber(value) or api.JS_ToFloat64(vm.context, &number, value) < 0) {
        return error.ExpectedNumber;
    }

    const in_range = std.math.isFinite(number) and number >= 0 and
        number <= std.math.maxInt(u32);

    if (!in_range or @floor(number) != number) {
        return error.ExpectedNumber;
    }

    return @intFromFloat(number);
}

/// `money(price)` or `money(price, "EUR")`: the amount `price` holds in the named currency,
/// else the site's default, else its first, written as the site writes it; "" when it holds
/// none. Answered as `[text, code, value]` (`["£9.25", "GBP", "9.25"]`): the page's runtime
/// makes it the text, which a page of markup writes with its value and code on it.
fn money(vm: *VM, ctx: anytype, args: Value) !Value {
    std.debug.assert(api.JS_IsArray(args));

    const price = try vm.item(args, 0);
    defer vm.free(price);
    const named = try vm.item(args, 1);
    defer vm.free(named);
    const wanted: ?[]const u8 = if (api.JS_IsString(named)) try string(vm, named) else null;

    if (!api.JS_IsObject(price)) {
        return vm.string("");
    }

    const codes = try property_names(vm, price);
    const currency = try ctx.money_code(wanted, codes) orelse return vm.string("");

    const held = try vm.get(price, currency);
    defer vm.free(held);
    var amount: i64 = 0;

    if (!api.JS_IsNumber(held) or api.JS_ToInt64(vm.context, &amount, held) < 0) {
        return vm.string("");
    }

    const digits: u8 = if (currency_model.find(currency)) |found| found.digits else 2;
    var value_buffer: [32]u8 = undefined;
    const parts = [_][]const u8{
        try ctx.money(amount, currency),
        currency,
        money_model.format_minor(&value_buffer, amount, digits),
    };
    const answer = try vm.check(api.JS_NewArray(vm.context));
    errdefer vm.free(answer);

    for (parts, 0..) |part, index| {
        const item = try vm.string(part);

        if (api.JS_SetPropertyUint32(vm.context, answer, @intCast(index), item) < 0) {
            return error.JavaScript;
        }
    }

    return answer;
}

/// What a page's script handed over, read as it lies: an object or array walked part by
/// part, never written as JSON in the script to be parsed here. Text the template's author
/// wrote is read as JSON (`find('post', '{"slug":"a"}')`, as the API has taken it).
fn parsed(vm: *VM, value: Value) !std.json.Value {
    std.debug.assert(!api.JS_IsException(value));

    if (api.JS_IsString(value)) {
        const text = try string(vm, value);

        // JSON at the edge: text the template's author wrote, a public way to call `find`.
        return std.json.parseFromSliceLeaky(std.json.Value, vm.arena, text, .{});
    }

    return walked(vm, value, 0);
}

pub fn walked(vm: *VM, value: Value, depth: u32) anyerror!std.json.Value {
    std.debug.assert(!api.JS_IsException(value));

    if (depth > 64) {
        return error.EntryNestingLimit;
    }

    if (api.JS_IsString(value)) {
        return .{
            .string = try string(vm, value),
        };
    }

    if (api.JS_IsNumber(value)) {
        var number: f64 = 0;

        if (api.JS_ToFloat64(vm.context, &number, value) < 0) return error.JavaScript;

        // As JSON.stringify reads it: a number with no JSON is null.
        if (!std.math.isFinite(number)) {
            return .null;
        }

        const whole = @floor(number) == number and @abs(number) < 9.007199254740992e15;

        return if (whole) .{
            .integer = @intFromFloat(number),
        } else .{
            .float = number,
        };
    }

    if (api.JS_IsBool(value)) {
        return .{
            .bool = api.JS_ToBool(vm.context, value) == 1,
        };
    }

    if (api.JS_IsNull(value) or api.JS_IsUndefined(value)) {
        return .null;
    }

    if (api.JS_IsArray(value)) {
        const count = try vm.length(value);
        var list: std.json.Array = .init(vm.arena);

        for (0..count) |index| {
            const item = try vm.item(value, @intCast(index));
            defer vm.free(item);

            try list.append(try walked(vm, item, depth + 1));
        }

        return .{
            .array = list,
        };
    }

    if (!api.JS_IsObject(value) or api.JS_IsFunction(vm.context, value)) {
        return .null;
    }

    return walked_object(vm, value, depth);
}

/// An object read as JSON.stringify reads it: what its `toJSON` answers when it has one (a
/// `Date`, as its ISO text), else its own fields, those holding `undefined` or a function
/// left out.
fn walked_object(vm: *VM, value: Value, depth: u32) anyerror!std.json.Value {
    std.debug.assert(api.JS_IsObject(value));

    const to_json = try vm.get(value, "toJSON");
    defer vm.free(to_json);

    if (api.JS_IsFunction(vm.context, to_json)) {
        const made = try vm.check(api.JS_Call(vm.context, to_json, value, 0, null));
        defer vm.free(made);

        return walked(vm, made, depth + 1);
    }

    var map: std.json.ObjectMap = .empty;

    for (try @import("render.zig").property_names(vm, value)) |name| {
        const item = try vm.get(value, name);
        defer vm.free(item);

        if (api.JS_IsUndefined(item) or api.JS_IsFunction(vm.context, item)) {
            continue;
        }

        try map.put(vm.arena, name, try walked(vm, item, depth + 1));
    }

    return .{
        .object = map,
    };
}

fn scalar_text(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    std.debug.assert(@backingInt(value) <= 8);

    return switch (value) {
        .string => |text| text,
        .integer => |number| std.fmt.allocPrint(arena, "{d}", .{number}),
        .bool => |flag| if (flag) "true" else "false",
        else => error.FindTakesOneField,
    };
}

fn number_of(object: std.json.Value, key: []const u8) ?u32 {
    std.debug.assert(key.len > 0);

    const value = object.object.get(key) orelse return null;

    if (value != .integer or value.integer < 0) {
        return null;
    }

    return @intCast(@min(value.integer, 200));
}

fn inferred_type(rel: []const u8) ![]const u8 {
    std.debug.assert(rel.len > 0);

    return routes.position_type(rel) orelse error.MissingType;
}
