//! How the reads a modifier notes are kept (`mod_reads.zig`), by a plugin compiled in and by
//! an installed plugin's module alike: what was asked stays the struct it is, the question
//! goes to Publr as that struct (an installed module's laid out, a compiled-in plugin's
//! dispatched with it), and the answer is kept as the struct Publr answered. A read is told
//! from another by its input's bytes (`laid_key.zig`); no text and no free-form value is
//! built for it.
const std = @import("std");
const builtin = @import("builtin");
const record = @import("../../operations/record.zig");
const laid_key = @import("laid_key.zig");
const mod_reads = @import("mod_reads.zig");
const guest = @import("guest.zig");

const Error = @import("../../publr/operation.zig").Error;
const Entry = mod_reads.Entry;
const Reads = mod_reads.Reads;

/// What a read is asked through: Publr behind the plugin's context; in a test, a stand-in
/// for it as well (`mod_reads.StandIn`).
const Behind = switch (guest.mode) {
    .sandboxed => guest.SandboxApi,
    .native => @import("context.zig").HostApi,
};
const apis = if (builtin.is_test) [_]type{ Behind, mod_reads.StandIn } else [_]type{Behind};

/// Which of `apis` `Api` is.
fn api_index(comptime Api: type) u32 {
    comptime {
        for (apis, 0..) |Known, index| {
            if (*Known == Api) {
                std.debug.assert(index < apis.len);

                return index;
            }
        }

        @compileError(@typeName(Api) ++ " asks no reads: Publr's context does");
    }
}

const AskFn = *const fn (
    api: *anyopaque,
    which: u32,
    arena: std.mem.Allocator,
    entry: *Entry,
) Error!void;

/// What an entry keeps beside its key: its input and answer as the structs they are.
pub const Held = struct {
    asked: ?*const anyopaque = null,
    out: ?*const anyopaque = null,
    /// The types the two are, by name: an answer is only ever read as what it was kept as.
    asked_as: []const u8 = "",
    out_as: []const u8 = "",
    ask: ?AskFn = null,
};

pub fn key(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    const made = try laid_key.of(arena, value);

    std.debug.assert(made.len <= std.math.maxInt(u32));

    return made;
}

/// `in` kept as it is, with the call that asks it and keeps the answer as an `Out`.
pub fn note(arena: std.mem.Allocator, comptime Out: type, in: anytype) error{OutOfMemory}!Held {
    const In = @TypeOf(in);
    const asked = try arena.create(In);
    const Asking = struct {
        fn ask(api: *anyopaque, which: u32, memory: std.mem.Allocator, entry: *Entry) Error!void {
            const given: *const In = @ptrCast(@alignCast(entry.held.asked.?));
            const out = memory.create(Out) catch return error.OutOfMemory;

            std.debug.assert(entry.name.len > 0);

            inline for (apis, 0..) |Api, index| {
                if (which == index) {
                    const through: *Api = @ptrCast(@alignCast(api));

                    out.* = through.call_named(Out, entry.name, given.*) catch |err| {
                        return refusal(err);
                    };
                }
            }

            entry.held.out = out;
        }
    };

    asked.* = in;

    std.debug.assert(@typeName(Out).len > 0);

    return .{
        .asked = asked,
        .asked_as = @typeName(In),
        .out_as = @typeName(Out),
        .ask = &Asking.ask,
    };
}

/// An error a call ended with, as a plugin's code is told it: core's own named as the SDK
/// names them.
fn refusal(err: anytype) Error {
    std.debug.assert(@errorName(err).len > 0);

    if (comptime guest.mode == .sandboxed) {
        return err;
    }

    return @import("../operation.zig").public_of(err);
}

pub fn same(entry: *const Entry, comptime Out: type) bool {
    std.debug.assert(entry.held.out_as.len > 0);

    return entry.held.out_as.ptr == @typeName(Out).ptr or
        std.mem.eql(u8, entry.held.out_as, @typeName(Out));
}

pub fn answered(entry: *const Entry) bool {
    std.debug.assert(entry.name.len > 0);

    return entry.held.out != null;
}

pub fn read(comptime Out: type, arena: std.mem.Allocator, entry: *const Entry) Error!Out {
    _ = arena;

    std.debug.assert(same(entry, Out));

    const out: *const Out = @ptrCast(@alignCast(entry.held.out orelse return error.NotYet));

    return out.*;
}

pub fn ask(api: anytype, arena: std.mem.Allocator, entry: *Entry) Error!void {
    std.debug.assert(entry.held.ask != null);

    return entry.held.ask.?(api, comptime api_index(@TypeOf(api)), arena, entry);
}

/// The plain `record.get`s noted, read together in one `record.list`; a list that fails
/// leaves each get to be read on its own.
pub fn gets(reads: *Reads, api: anytype) Error!void {
    var ids: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList(*Entry) = .empty;

    for (reads.entries.items) |*entry| {
        const id = plain_get(entry) orelse continue;

        ids.append(reads.arena, id) catch return error.OutOfMemory;
        found.append(reads.arena, entry) catch return error.OutOfMemory;
    }

    if (ids.items.len == 0) {
        return;
    }

    std.debug.assert(ids.items.len <= record.list_max);

    const asked: record.List.In = .{
        .ids = ids.items,
        .limit = @intCast(ids.items.len),
        .documents = true,
        .expand = false,
        .purpose = .edit,
    };
    const List = record.List;
    const listed = api.call_named(List.Out, List.name, asked) catch return;

    if (listed.documents.len != listed.records.len) {
        return error.Invalid;
    }

    for (found.items, ids.items) |entry, id| {
        const got = mod_reads.got_of(listed, id) orelse continue;
        const out = reads.arena.create(record.Get.Out) catch return error.OutOfMemory;

        out.* = got;
        entry.held.out = out;
    }
}

/// The id of a noted `record.get` that asks for the record as stored and is read as the
/// operation's own answer: what a list of ids reads too.
fn plain_get(entry: *const Entry) ?[]const u8 {
    std.debug.assert(entry.name.len > 0);

    if (entry.settled() or !std.mem.eql(u8, entry.name, record.Get.name)) {
        return null;
    }

    const typed = std.mem.eql(u8, entry.held.asked_as, @typeName(record.Get.In)) and
        std.mem.eql(u8, entry.held.out_as, @typeName(record.Get.Out));

    if (!typed) {
        return null;
    }

    const in: *const record.Get.In = @ptrCast(@alignCast(entry.held.asked.?));

    return if (mod_reads.plain(in.*)) in.id else null;
}
