//! A render's values in the script engine, for the views' compiled expressions: what
//! `expressions.zig` hands pjsx's runtime as its `Expressions`. A value is made through the
//! engine's C API and an answer is read off it where it lies, as `JSON.stringify` would have
//! it, with no JSON text in between.
const std = @import("std");
const runtime = @import("runtime");
const engine = @import("../../template/javascript/vm.zig");

const api = engine.api;
const VM = engine.VM;
const Raw = runtime.Raw;

pub fn raw_of(value: engine.Value) Raw {
    comptime std.debug.assert(@sizeOf(engine.Value) <= @sizeOf(Raw));

    var raw: Raw = .{
        .bits = .{ 0, 0 },
    };

    @memcpy(std.mem.asBytes(&raw)[0..@sizeOf(engine.Value)], std.mem.asBytes(&value));

    return raw;
}

pub fn value_of(raw: Raw) engine.Value {
    var value: engine.Value = undefined;

    @memcpy(std.mem.asBytes(&value), std.mem.asBytes(&raw)[0..@sizeOf(engine.Value)]);
    std.debug.assert(!api.JS_IsException(value));

    return value;
}

/// A value just made: the engine makes none only when its heap is full.
fn made_or_full(vm: *VM, value: engine.Value) error{OutOfMemory}!engine.Value {
    std.debug.assert(vm.roots.items.len <= 65536);

    if (api.JS_IsException(value)) {
        return full(vm);
    }

    return value;
}

/// The engine's own out-of-memory error taken off it, and answered as one.
fn full(vm: *VM) error{OutOfMemory} {
    const exception = api.JS_GetException(vm.context);

    std.debug.assert(!api.JS_IsException(exception));
    vm.free(exception);

    return error.OutOfMemory;
}

pub fn make(vm: *VM, made: runtime.Made) error{OutOfMemory}!engine.Value {
    const context = vm.context;

    std.debug.assert(made != .string or made.string.len < std.math.maxInt(i32));

    return switch (made) {
        .undefined => api.publr_js_undefined(),
        .null => api.publr_js_null(),
        .boolean => |yes| api.publr_js_boolean(context, @intFromBool(yes)),
        .number => |number| api.JS_NewNumber(context, number),
        .string => |text| made_or_full(vm, api.JS_NewStringLen(context, text.ptr, text.len)),
        .list => made_or_full(vm, api.JS_NewArray(context)),
        .object => made_or_full(vm, api.JS_NewObject(context)),
        .object_over => |under| made_or_full(vm, api.JS_NewObjectProto(context, value_of(under))),
    };
}

/// A field of the object's own, as a JSON reader sets it: no setter runs, `__proto__` is a
/// name like any other. Takes `value`.
pub fn set_field(
    vm: *VM,
    object: engine.Value,
    name: [:0]const u8,
    value: engine.Value,
) error{OutOfMemory}!void {
    std.debug.assert(api.JS_IsObject(object));

    const flags = api.JS_PROP_C_W_E;

    if (api.JS_DefinePropertyValueStr(vm.context, object, name.ptr, value, flags) < 0) {
        return full(vm);
    }
}

/// Takes `value`.
pub fn set_item(
    vm: *VM,
    list: engine.Value,
    index: u32,
    value: engine.Value,
) error{OutOfMemory}!void {
    std.debug.assert(api.JS_IsArray(list));

    const flags = api.JS_PROP_C_W_E;

    if (api.JS_DefinePropertyValueUint32(vm.context, list, index, value, flags) < 0) {
        return full(vm);
    }
}

/// An answer, or a part of one: a scalar as itself, its text in `arena`; an array or object
/// in `object`, which is then the caller's to free; what JSON leaves out as `undefined`.
pub const Read = union(enum) {
    scalar: runtime.Value,
    object: engine.Value,
};

/// `given` as JSON has it, freed here. `normal` is the program's `__publr_read`, asked only
/// for what is neither a scalar, a list nor a plain object.
pub fn read(
    vm: *VM,
    arena: std.mem.Allocator,
    normal: engine.Value,
    given: engine.Value,
) !Read {
    std.debug.assert(api.JS_IsFunction(vm.context, normal));

    defer vm.free(given);

    if (try scalar(vm, arena, given)) |value| {
        return .{
            .scalar = value,
        };
    }

    if (try is_plain(vm, given)) {
        return .{
            .object = vm.dup(given),
        };
    }

    const value = try vm.call(normal, &.{given});
    defer vm.free(value);

    if (try scalar(vm, arena, value)) |found| {
        return .{
            .scalar = found,
        };
    }

    std.debug.assert(api.JS_IsObject(value));

    return .{
        .object = vm.dup(value),
    };
}

/// Null for what is not a scalar.
fn scalar(vm: *VM, arena: std.mem.Allocator, value: engine.Value) !?runtime.Value {
    std.debug.assert(!api.JS_IsException(value));

    if (api.JS_IsString(value)) {
        return .{
            .string = try text_in(vm, arena, value),
        };
    }

    if (api.JS_IsNumber(value)) {
        var number: f64 = 0;

        if (api.JS_ToFloat64(vm.context, &number, value) < 0) {
            return error.JavaScript;
        }

        // JSON has no NaN, no infinity and no negative zero.
        if (!std.math.isFinite(number)) {
            return .null;
        }

        return .{
            .number = if (number == 0) 0 else number,
        };
    }

    if (api.JS_IsBool(value)) {
        return .{
            .boolean = api.JS_ToBool(vm.context, value) == 1,
        };
    }

    if (api.JS_IsNull(value)) {
        return .null;
    }

    return if (api.JS_IsUndefined(value)) .undefined else null;
}

/// A list or an object with no `toJSON` that is made of nothing else: what JSON writes as it
/// stands.
fn is_plain(vm: *VM, value: engine.Value) !bool {
    std.debug.assert(!api.JS_IsException(value));

    if (!api.JS_IsObject(value) or api.JS_IsFunction(vm.context, value)) {
        return false;
    }

    const to_json = try vm.get(value, "toJSON");
    defer vm.free(to_json);

    if (api.JS_IsFunction(vm.context, to_json)) {
        return false;
    }

    if (api.JS_IsArray(value)) {
        return true;
    }

    // A boxed text or number has a prototype of its own over the plain one.
    const prototype = try vm.check(api.JS_GetPrototype(vm.context, value));
    defer vm.free(prototype);

    if (!api.JS_IsObject(prototype)) {
        return true;
    }

    const above = try vm.check(api.JS_GetPrototype(vm.context, prototype));
    defer vm.free(above);

    return api.JS_IsNull(above);
}

/// A JavaScript string copied into `arena`; half of a surrogate pair is no text a page can
/// hold, an error as a JSON reader has it.
fn text_in(vm: *VM, arena: std.mem.Allocator, value: engine.Value) ![]const u8 {
    std.debug.assert(api.JS_IsString(value));

    var size: usize = 0;
    const bytes = api.JS_ToCStringLen(vm.context, &size, value) orelse return full(vm);
    defer api.JS_FreeCString(vm.context, bytes);

    if (!std.unicode.utf8ValidateSlice(bytes[0..size])) {
        return error.InvalidText;
    }

    return arena.dupe(u8, bytes[0..size]);
}

pub fn length(vm: *VM, value: engine.Value) !?u32 {
    std.debug.assert(!api.JS_IsException(value));

    if (!api.JS_IsArray(value)) {
        return null;
    }

    var count: i64 = 0;

    if (api.JS_GetLength(vm.context, value, &count) < 0) {
        return error.JavaScript;
    }

    return std.math.cast(u32, count) orelse error.ListTooLong;
}

/// The field `name` the object holds itself, as `JSON.stringify` would list it; null for one
/// it does not hold, and off a list.
pub fn own_field(vm: *VM, object: engine.Value, name: [:0]const u8) !?engine.Value {
    std.debug.assert(api.JS_IsObject(object));

    if (api.JS_IsArray(object)) {
        return null;
    }

    const atom = api.JS_NewAtomLen(vm.context, name.ptr, name.len);

    if (atom == api.JS_ATOM_NULL) {
        return full(vm);
    }

    defer api.JS_FreeAtom(vm.context, atom);

    var held: api.JSPropertyDescriptor = undefined;
    const found = api.JS_GetOwnProperty(vm.context, &held, object, atom);

    if (found < 0) {
        return error.JavaScript;
    }

    if (found == 0) {
        return null;
    }

    defer vm.free(held.getter);
    defer vm.free(held.setter);

    if (held.flags & api.JS_PROP_ENUMERABLE == 0) {
        vm.free(held.value);

        return null;
    }

    if (held.flags & api.JS_PROP_GETSET == 0) {
        return held.value;
    }

    vm.free(held.value);

    return try vm.check(api.JS_GetProperty(vm.context, object, atom));
}
