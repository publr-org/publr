//! `project.put`: anything the project stores put exactly as another copy of it keeps it,
//! with its ids.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/project/put.zig");
const store = @import("../../store.zig");
const operation_define = @import("../../publr/plugin/operation_define.zig");
const record_operations = @import("../record.zig");
const term_operations = @import("../term.zig");
const changes = @import("changes.zig");
const media_edit = @import("../media/edit.zig");
const trash = @import("../trash.zig");
const waiting = @import("put_waiting.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Json = sdk.operation.Json;
const Scratch = sdk.Scratch;
const stored_rows = store.stored_rows;
const records = record_operations.domain.lifecycle;
const terms = term_operations.domain.lifecycle;

pub const units_max = public.units_max;

pub const Unit = public.Unit;

pub const Done = public.Done;

pub const Put = struct {
    pub const shape = public.Put;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const untrusted_callers = shape.untrusted_callers;
    pub const answer = shape.answer;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.units.len > units_max) {
            return error.Invalid;
        }

        const kinds = try ctx.arena.alloc(stored_rows.Kind, in.units.len);
        const befores = try ctx.arena.alloc(Before, in.units.len);
        const outcomes = try ctx.arena.alloc(stored_rows.Outcome, in.units.len);
        const done = try ctx.arena.alloc(Done, in.units.len);
        const working = try Working.of(ctx);

        for (in.units, kinds, befores) |unit, *kind_slot, *before| {
            kind_slot.* = try checked(unit);

            const begun = working.begin(ctx);
            defer working.end(ctx);

            const was = try landing(ctx, kind_slot.*, unit.id);

            // A file removed goes to the trash as `media.delete` puts it there.
            if (was == .record and was.record.file != null) {
                if (try removes(ctx.arena, unit.rows)) {
                    try media_edit.keep_in_trash(ctx, was.record.file.?);
                }
            }

            before.* = try kept_copy(Before, working.kept, was);
            working.given_back(begun);
        }

        for (in.units, kinds, outcomes, done) |unit, unit_kind, *outcome, *slot| {
            const rows_shape = stored_rows.shape_of(unit_kind);
            const begun = working.begin_for(ctx, unit.rows.bytes.len);
            defer working.end(ctx);

            const rows = (try unit.rows.to_text(ctx.arena));
            const result = try stored_rows.put(ctx.db, ctx.arena, rows_shape, unit.id, rows);

            outcome.* = result.outcome;

            const by_handle = unit_kind == .content_type or unit_kind == .taxonomy;

            slot.* = .{
                .kind = unit.kind,
                .id = unit.id,
                .outcome = @tagName(result.outcome),
                .handle = if (by_handle and result.own.len > 0)
                    try working.kept.dupe(u8, try handle_of(ctx.arena, result.own))
                else
                    "",
            };
            working.given_back(begun);
        }

        // Types put in this call are read afresh; everything is in place before anything
        // lands, so a reference to a unit of the same call (or of the write's calls before,
        // `more`) finds it live.
        ctx.forget_definitions();

        if (in.more) {
            try wait_all(ctx, working, in.units, befores, outcomes);
            // The write may commit only once a call without `more` lands them.
            ctx.puts_waiting = true;
        } else {
            try waiting.land_each(ctx, Waiting, working, landed_waiting);
            ctx.puts_waiting = false;
            try land_all(ctx, working, in.units, befores, outcomes);
        }

        return .{
            .put = done,
        };
    }
};

/// A unit put with `more`, as it waits for the write's last call: what it was, and what
/// putting it did.
const Waiting = struct {
    before: Before,
    outcome: stored_rows.Outcome,
};

/// The call's units landed, once every unit of the write is in place.
fn land_all(
    ctx: *Ctx,
    working: Working,
    units: []const Unit,
    befores: []const Before,
    outcomes: []const stored_rows.Outcome,
) Error!void {
    std.debug.assert(units.len == befores.len);
    std.debug.assert(units.len == outcomes.len);

    for (units, befores, outcomes) |unit, before, outcome| {
        if (outcome == .unchanged) {
            continue;
        }

        const begun = working.begin(ctx);
        defer working.end(ctx);

        try landed(ctx, unit.id, before);
        try file_landed(ctx, unit.id, before, outcome);
        working.given_back(begun);
    }
}

/// The call's units kept to land with the write's last call (`more`).
fn wait_all(
    ctx: *Ctx,
    working: Working,
    units: []const Unit,
    befores: []const Before,
    outcomes: []const stored_rows.Outcome,
) Error!void {
    std.debug.assert(units.len == befores.len);
    std.debug.assert(units.len == outcomes.len);

    for (units, befores, outcomes) |unit, before, outcome| {
        if (outcome == .unchanged) {
            continue;
        }

        const begun = working.begin(ctx);
        defer working.end(ctx);

        try waiting.keep(ctx, Waiting, unit.id, .{
            .before = before,
            .outcome = outcome,
        });
        working.given_back(begun);
    }
}

fn landed_waiting(ctx: *Ctx, id: []const u8, unit: Waiting) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(unit.outcome != .unchanged);

    try landed(ctx, id, unit.before);
    try file_landed(ctx, id, unit.before, unit.outcome);
}

/// Where each unit's landing works: the request's scratch, given back once the unit is
/// done, so a call's memory is what it answers and keeps (each unit's outcome and what its
/// record was), never every unit's reads. A unit refused keeps its scratch, where its
/// problems are. A caller already working in the scratch has the unit work where it works.
pub const Working = struct {
    kept: std.mem.Allocator,
    scratch: ?*Scratch,

    pub fn of(ctx: *Ctx) Error!Working {
        const scratch = try ctx.scratch();

        return .{
            .kept = ctx.arena,
            .scratch = if (scratch.holds(ctx.arena)) null else scratch,
        };
    }

    pub fn begin(working: *const Working, ctx: *Ctx) ?Scratch.Mark {
        std.debug.assert(ctx.arena.ptr == working.kept.ptr);

        const scratch = working.scratch orelse return null;

        ctx.arena = scratch.allocator();

        return scratch.mark();
    }

    /// `begin`, for a unit whose rows are `bytes` long: one too large for the scratch (an
    /// installed plugin's row with its modules' manifests) works in the call's own memory.
    pub fn begin_for(working: *const Working, ctx: *Ctx, bytes: u64) ?Scratch.Mark {
        std.debug.assert(ctx.arena.ptr == working.kept.ptr);

        const scratch = working.scratch orelse return null;

        // Read whole and parsed, rows take several times their length.
        if (bytes * 8 > scratch.fixed.buffer.len) {
            return null;
        }

        return working.begin(ctx);
    }

    /// The unit's work is over, landed or refused: the call works in its own memory again.
    pub fn end(working: *const Working, ctx: *Ctx) void {
        ctx.arena = working.kept;
    }

    /// The unit landed: what it worked with is given back.
    pub fn given_back(working: *const Working, begun: ?Scratch.Mark) void {
        std.debug.assert(working.scratch != null or begun == null);

        const scratch = working.scratch orelse return;
        // A unit that worked in the call's own memory (`begin_for`): nothing to give back.
        const mark = begun orelse return;

        scratch.rewind(mark);
    }
};

/// `value` with every text it holds copied into `arena`.
fn kept_copy(comptime Kept: type, arena: std.mem.Allocator, value: Kept) Error!Kept {
    if (Kept == std.json.Value) {
        return tree_copy(arena, value);
    }

    switch (@typeInfo(Kept)) {
        .optional => |optional| {
            const held = value orelse return null;

            return try kept_copy(optional.child, arena, held);
        },
        .pointer => {
            comptime std.debug.assert(Kept == []const u8);

            return try arena.dupe(u8, value);
        },
        .@"struct" => |info| {
            var copy: Kept = value;

            inline for (info.field_names, info.field_types) |name, Field| {
                const held = @field(value, name);

                @field(copy, name) = try kept_copy(Field, arena, held);
            }

            return copy;
        },
        .@"union" => {
            switch (value) {
                inline else => |held, tag| {
                    const copy = try kept_copy(@TypeOf(held), arena, held);

                    return @unionInit(Kept, @tagName(tag), copy);
                },
            }
        },
        .bool, .int, .void => return value,
        else => @compileError("no copy of " ++ @typeName(Kept)),
    }
}

/// A document's tree with every text, list and object it holds copied into `arena`.
fn tree_copy(arena: std.mem.Allocator, value: std.json.Value) Error!std.json.Value {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    switch (value) {
        .string => |text| return .{
            .string = try arena.dupe(u8, text),
        },
        .number_string => |digits| return .{
            .number_string = try arena.dupe(u8, digits),
        },
        .array => |items| {
            var copy = std.json.Array.initCapacity(arena, items.items.len) catch {
                return error.OutOfMemory;
            };

            for (items.items) |item| {
                copy.appendAssumeCapacity(try tree_copy(arena, item));
            }

            return .{
                .array = copy,
            };
        },
        .object => |object| {
            var copy: std.json.ObjectMap = .empty;

            copy.ensureTotalCapacity(arena, object.count()) catch return error.OutOfMemory;

            var entries = object.iterator();

            while (entries.next()) |entry| {
                const key = try arena.dupe(u8, entry.key_ptr.*);

                copy.putAssumeCapacity(key, try tree_copy(arena, entry.value_ptr.*));
            }

            return .{
                .object = copy,
            };
        },
        else => return value,
    }
}

fn checked(unit: Unit) Error!stored_rows.Kind {
    std.debug.assert(units_max > 0);

    if (unit.id.len == 0 or unit.id.len > 256) {
        return error.Invalid;
    }

    return std.meta.stringToEnum(stored_rows.Kind, unit.kind) orelse error.Invalid;
}

const Before = union(enum) {
    none,
    record: Recorded,
    term: ?terms.Before,
    /// The collection the record was in, when it was there.
    internal: ?store.internal_records.Owner,
};

fn landing(ctx: *Ctx, kind: stored_rows.Kind, id: []const u8) Error!Before {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    return switch (kind) {
        .record => .{
            .record = .{
                .was = try records.landing(ctx, id),
                .file = try store.media.get(ctx.db, ctx.arena, id),
            },
        },
        .term => .{
            .term = try terms.landing(ctx, id),
        },
        .internal => .{
            .internal = try store.internal_records.owner_of(ctx.db, ctx.arena, id),
        },
        else => .none,
    };
}

/// What follows a unit written: records and terms land as a person's change; an internal
/// record raises its own keys and every key of its collection where it was and where it is:
/// a move does not say which values it was found by.
fn landed(ctx: *Ctx, id: []const u8, before: Before) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    switch (before) {
        .record => |was| return records.landed(ctx, id, was.was),
        .term => |was| return terms.landed(ctx, id, was),
        .internal => |was| {
            const now = try store.internal_records.owner_of(ctx.db, ctx.arena, id);

            for ([_]?store.internal_records.Owner{ was, now }) |each| {
                const collection = each orelse continue;

                for ([_]?[]const u8{ id, null }) |which| {
                    const plugin = collection.plugin;

                    changes.internal_changed(ctx, plugin, collection.kind, which) catch |err| {
                        if (err == error.OutOfMemory) {
                            return error.OutOfMemory;
                        }

                        ctx.dependency_failure = true;
                    };
                }
            }
        },
        .none => {},
    }
}

/// A record before it is put: as a document, and its row in the media library when it is a
/// file.
const Recorded = struct {
    was: ?records.Before,
    file: ?store.media.Row,
};

/// Whether the rows given remove the record: no row of its own.
fn removes(arena: std.mem.Allocator, rows: Json) Error!bool {
    std.debug.assert(rows.bytes.len > 0);

    const parsed = try rows.tree(arena);

    if (parsed != .object) {
        return error.Invalid;
    }

    const own = parsed.object.get("records") orelse return true;

    return own != .array or own.array.items.len == 0;
}

/// What follows a file's record put: removed, its file set aside in the trash beside the
/// copy kept there; put again, its resized copies made anew (its focal point may have moved),
/// and a file it no longer names gone.
fn file_landed(ctx: *Ctx, id: []const u8, before: Before, outcome: stored_rows.Outcome) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(outcome != .unchanged);

    if (before != .record) {
        return;
    }

    const was = before.record.file orelse {
        return if (outcome == .added) came_back(ctx, id) else {};
    };

    if (outcome == .removed) {
        return trash.set_aside(ctx, was.storage_key);
    }

    const files = ctx.files orelse return;
    const now = try store.media.get(ctx.db, ctx.arena, id);

    files.clear_copies(was.storage_key);

    if (now == null or !std.mem.eql(u8, now.?.storage_key, was.storage_key)) {
        files.remove(.files, was.storage_key);
    }
}

/// A file put back where it had been removed (a removal rolled back): what the trash kept of
/// it goes, since it is in the library again.
fn came_back(ctx: *Ctx, id: []const u8) Error!void {
    std.debug.assert(id.len > 0);

    const now = try store.media.get(ctx.db, ctx.arena, id) orelse return;
    var dropped: u32 = 0;

    while (try store.trash.id_of(ctx.db, ctx.arena, "media", id)) |entry| {
        std.debug.assert(dropped < units_max);

        _ = try store.trash.delete(ctx.db, entry);
        dropped += 1;
    }

    if (dropped > 0) {
        if (ctx.files) |files| files.remove(.trash, now.storage_key);
    }
}

/// A type's or a taxonomy's handle, from its row.
fn handle_of(arena: std.mem.Allocator, own: []const u8) Error![]const u8 {
    std.debug.assert(own.len > 0);

    const Row = struct {
        handle: []const u8,
    };
    // JSON at the edge: the type's row as the database writes it out (canonical JSON).
    const rows = std.json.parseFromSliceLeaky([]const Row, arena, own, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };

    if (rows.len != 1) {
        return error.Invalid;
    }

    return rows[0].handle;
}
