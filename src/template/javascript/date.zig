//! `Publr.build.date(moment, { zone, format })` in a template's script: a moment written on
//! a zone's clock, the site's unless the page names one, with month and weekday names in the
//! page's language (`Publr.tx('month', 'January')`, `'month short'`, `'weekday'`,
//! `'weekday short'`; English where the page has no catalogue).
const std = @import("std");
const runtime = @import("runtime");
const engine = @import("vm.zig");
const translate = @import("translate.zig");
const date_format = @import("../../model/date_format.zig");
const zone = @import("../../lib/zone.zig");
const imports = @import("../imports.zig");

const VM = engine.VM;
const Value = engine.Value;
const api = engine.api;

/// The furthest moment from 1970 a JavaScript `Date` holds, in ms.
const moment_ms_max: f64 = 8.64e15;

/// `[moment_ms, zone, format]`, as the runtime's `date` passes them: a number, a zone's name
/// or empty for the site's, a pattern or empty for the default.
pub fn dated(vm: *VM, ctx: anytype, rel: []const u8, args: Value) !Value {
    std.debug.assert(api.JS_IsArray(args));
    std.debug.assert(rel.len > 0);

    const moment = try translate.number_at(vm, args, 0);
    const named = try translate.text_at(vm, args, 1);
    const format = try translate.text_at(vm, args, 2);

    if (std.math.isNan(moment) or @abs(moment) > moment_ms_max) {
        return error.InvalidDate;
    }

    if (format.len > date_format.format_len_max) {
        return error.DateFormatTooLong;
    }

    const rule = try ctx.zone_rule(named) orelse return error.UnknownTimeZone;
    const utc_ms: i64 = @intFromFloat(@floor(moment));
    const offset_ms = zone.offset_ms(rule, utc_ms);
    const names = if (date_format.uses_names(format))
        try names_of(vm.arena, ctx, rel)
    else
        date_format.english;
    const text = try date_format.write(vm.arena, format, utc_ms, offset_ms, &names);

    return vm.string(text);
}

fn names_of(arena: std.mem.Allocator, ctx: anytype, rel: []const u8) !date_format.Names {
    std.debug.assert(rel.len > 0);
    std.debug.assert(date_format.english.months.len == 12);

    const translator = if (@hasDecl(@TypeOf(ctx.*), "language"))
        (try ctx.language()).translator
    else
        null;
    const domain = imports.domain_of(rel);
    var names = date_format.english;

    for (&names.months, &names.months_short) |*long, *short| {
        long.* = try word(arena, translator, domain, "month", long.*);
        short.* = try word(arena, translator, domain, "month short", short.*);
    }

    for (&names.weekdays, &names.weekdays_short) |*long, *short| {
        long.* = try word(arena, translator, domain, "weekday", long.*);
        short.* = try word(arena, translator, domain, "weekday short", short.*);
    }

    return names;
}

fn word(
    arena: std.mem.Allocator,
    translator: ?*const anyopaque,
    domain: []const u8,
    context: []const u8,
    id: []const u8,
) ![]const u8 {
    std.debug.assert(context.len > 0);
    std.debug.assert(id.len > 0);

    return runtime.translate(arena, translator, .{
        .domain = domain,
        .context = context,
        .id = id,
        .plural = "",
        .count = null,
        .values = &.{},
    });
}
