//! What a modifier reads while it runs over a batch. The first pass only notes each read and
//! answers `error.NotYet`; `settle` then reads what was noted, and the next pass is answered
//! from it. A record's handle notes a `get` by its type (`Typed`): every id of one type is
//! read in one call, laid out as the record's own struct. Any other read is noted by its
//! input: the plain `record.get`s together in one `record.list`, the rest once per distinct
//! input.
//!
//! A read is noted and its answer kept as the structs they are, in a plugin compiled in and
//! in an installed plugin's module alike: told apart by the input's bytes, asked of Publr
//! with the struct, never written or parsed as text or a free-form value
//! (`mod_reads_laid.zig`).
const std = @import("std");
const id_map = @import("../../publr/plugin/id_map.zig");
const sdk = @import("../../sdk.zig");
const record = @import("../../operations/record.zig");

const Error = @import("../../publr/operation.zig").Error;

/// A read that depends on a read takes another round; past this the item stays as it was.
pub const rounds_max: u32 = 4;
pub const entries_max: u32 = 512;

/// How a noted read and its answer are kept, and how one is asked of Publr: as the structs
/// they are, in either build (`mod_reads_laid.zig`).
const kept = @import("mod_reads_laid.zig");

/// Whether a `record.get` asks for the record as stored: what a list of ids reads too.
pub fn plain(in: record.Get.In) bool {
    const stored = in.purpose == .edit and in.slot == null and in.dimensions.pairs.len == 0;

    return stored and in.id.len > 0;
}

/// What `record.get` answers for `id`, from a list that read it; null when it did not.
pub fn got_of(listed: record.List.Out, id: []const u8) ?record.Get.Out {
    std.debug.assert(id.len > 0);
    std.debug.assert(listed.documents.len == listed.records.len);

    for (listed.records, listed.documents) |row, document| {
        if (std.mem.eql(u8, row.id, id)) {
            return .{
                .record = row,
                .slot = "live",
                .document = document,
            };
        }
    }

    return null;
}

pub const Entry = struct {
    name: []const u8,
    /// What was asked, as bytes that are the same for the same input (`laid_key.zig`).
    input: []const u8,
    failed: ?Error = null,
    held: kept.Held = .{},

    pub fn settled(entry: *const Entry) bool {
        return kept.answered(entry) or entry.failed != null;
    }
};

/// How many record types one batch reads by id.
pub const types_max: u32 = 64;

/// The records of one type a modifier reads by id over a batch: the ids are noted on the
/// first pass, read together in one call laid out as the plugin's own struct, and answered
/// from here on the next. No answer is written or read as a free-form value on the way.
/// The record's handle owns what `items` holds and how they are read (`settle`).
pub const Typed = struct {
    /// The record type, as the handle names it.
    key: []const u8,
    ids: std.ArrayList([]const u8) = .empty,
    /// How many of `ids` were read already.
    asked: u32 = 0,
    /// Where each id read is among the handle's items, or how its read failed.
    found: id_map.Map(Answer) = .empty,
    noted: id_map.Map(void) = .empty,
    /// The handle's own list of the records read.
    items: ?*anyopaque = null,
    /// The plugin's context the handle reads through, as the handle keeps it.
    reader: ?*anyopaque = null,
    /// Reads `ids[asked..]` and keeps them.
    settle: *const fn (typed: *Typed, arena: std.mem.Allocator) Error!void,

    pub const Answer = union(enum) {
        at: u32,
        failed: Error,
    };

    /// Where the record `id` is among the items read; `error.NotYet` with the id noted when
    /// it was not read yet, or the error its read ended with.
    pub fn where(typed: *Typed, arena: std.mem.Allocator, id: []const u8) Error!u32 {
        std.debug.assert(id.len > 0);
        std.debug.assert(typed.asked <= typed.ids.items.len);

        if (typed.found.get(id)) |answer| {
            return switch (answer) {
                .at => |index| index,
                .failed => |err| err,
            };
        }

        if (!typed.noted.contains(id)) {
            if (typed.ids.items.len >= entries_max) {
                return error.Invalid;
            }

            const kept_id = arena.dupe(u8, id) catch return error.OutOfMemory;

            typed.ids.append(arena, kept_id) catch return error.OutOfMemory;
            typed.noted.put(arena, kept_id, {}) catch return error.OutOfMemory;
        }

        return error.NotYet;
    }

    /// The ids noted and not read yet.
    pub fn pending(typed: *const Typed) []const []const u8 {
        std.debug.assert(typed.asked <= typed.ids.items.len);

        return typed.ids.items[typed.asked..];
    }
};

pub const Reads = struct {
    arena: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    typed: std.ArrayList(*Typed) = .empty,

    /// The batch of record type `key`, made with `settle` the first time it is asked for.
    pub fn typed_of(
        self: *Reads,
        key: []const u8,
        settle_with: *const fn (*Typed, std.mem.Allocator) Error!void,
    ) Error!*Typed {
        std.debug.assert(key.len > 0);
        std.debug.assert(self.typed.items.len <= types_max);

        for (self.typed.items) |held| {
            if (held.key.ptr == key.ptr or std.mem.eql(u8, held.key, key)) {
                return held;
            }
        }

        if (self.typed.items.len == types_max) {
            return error.Invalid;
        }

        const made = self.arena.create(Typed) catch return error.OutOfMemory;

        made.* = .{
            .key = key,
            .settle = settle_with,
        };
        self.typed.append(self.arena, made) catch return error.OutOfMemory;

        return made;
    }

    /// The answer kept for this call, or a note of it and `error.NotYet`.
    pub fn answer(
        self: *Reads,
        comptime Out: type,
        name: []const u8,
        in: anytype,
    ) Error!Out {
        std.debug.assert(name.len > 0);
        std.debug.assert(self.entries.items.len <= entries_max);

        const input = kept.key(self.arena, in) catch {
            return error.OutOfMemory;
        };

        for (self.entries.items) |*entry| {
            const same = std.mem.eql(u8, entry.name, name) and
                std.mem.eql(u8, entry.input, input) and kept.same(entry, Out);

            if (!same) {
                continue;
            }

            if (entry.failed) |err| {
                return err;
            }

            return kept.read(Out, self.arena, entry);
        }

        if (self.entries.items.len == entries_max) {
            return error.Invalid;
        }

        self.entries.append(self.arena, .{
            .name = name,
            .input = input,
            .held = try kept.note(self.arena, Out, in),
        }) catch return error.OutOfMemory;

        return error.NotYet;
    }

    /// Whether a read is noted and not answered yet.
    pub fn waiting(self: *const Reads) bool {
        std.debug.assert(self.entries.items.len <= entries_max);

        for (self.typed.items) |held| {
            if (held.pending().len > 0) {
                return true;
            }
        }

        for (self.entries.items) |*entry| {
            if (!entry.settled()) {
                return true;
            }
        }

        return false;
    }

    /// Answers every noted read through `api`: the plain `record.get`s together in
    /// one `record.list`, anything else once each, and so is a get the list did not reach (a
    /// plugin's list reaches only the types its grant names).
    pub fn settle(self: *Reads, ctx: anytype) Error!void {
        const api = @import("context.zig").behind_of(ctx);

        std.debug.assert(self.entries.items.len <= entries_max);

        for (self.typed.items) |held| {
            if (held.pending().len > 0) {
                try held.settle(held, self.arena);
            }

            std.debug.assert(held.pending().len == 0);
        }

        try kept.gets(self, api);

        for (self.entries.items) |*entry| {
            if (entry.settled()) {
                continue;
            }

            kept.ask(api, self.arena, entry) catch |err| {
                entry.failed = err;
            };
        }

        std.debug.assert(!self.waiting());
    }
};

/// A stand-in for Publr behind a plugin's context, for a test: `record.list` reads `p1`,
/// any other call is refused with `refused`. It counts the calls.
pub const StandIn = struct {
    reads: ?*Reads = null,
    memory: std.mem.Allocator,
    calls: u32 = 0,
    refused: Error = error.Denied,

    pub fn arena(self: *const StandIn) std.mem.Allocator {
        std.debug.assert(self.calls <= entries_max + 1);

        return self.memory;
    }

    pub fn call_named(self: *StandIn, comptime Out: type, name: []const u8, in: anytype) Error!Out {
        _ = in;

        std.debug.assert(name.len > 0);

        self.calls += 1;

        if (comptime Out == record.List.Out) {
            if (std.mem.eql(u8, name, record.List.name)) {
                var row = @import("../../publr/operations/record.zig").example_record;

                row.id = "p1";

                const rows = self.memory.dupe(@TypeOf(row), &.{row}) catch {
                    return error.OutOfMemory;
                };

                return .{
                    .records = rows,
                    .documents = &.{@import("../operation.zig").Json.object},
                };
            }
        }

        return self.refused;
    }
};

test "gets wait for the batch, then come from one list; one it misses is read on its own" {
    const Query = struct {
        text: []const u8,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reads: Reads = .{
        .arena = arena,
    };
    var fake: StandIn = .{
        .memory = arena,
    };

    const first = reads.answer(record.Get.Out, record.Get.name, record.Get.In{
        .id = "p1",
        .purpose = .edit,
    });
    const second = reads.answer(record.Get.Out, record.Get.name, record.Get.In{
        .id = "p2",
        .purpose = .edit,
    });
    const other = reads.answer(record.List.Out, "record.query", Query{
        .text = "x",
    });

    try std.testing.expectError(error.NotYet, first);
    try std.testing.expectError(error.NotYet, second);
    try std.testing.expectError(error.NotYet, other);
    try std.testing.expect(reads.waiting());

    try reads.settle(&fake);
    try std.testing.expectEqual(@as(u32, 3), fake.calls);
    try std.testing.expect(!reads.waiting());

    const got = try reads.answer(record.Get.Out, record.Get.name, record.Get.In{
        .id = "p1",
        .purpose = .edit,
    });

    try std.testing.expectEqualStrings("p1", got.record.id);
    try std.testing.expectError(error.Denied, reads.answer(
        record.Get.Out,
        record.Get.name,
        record.Get.In{
            .id = "p2",
            .purpose = .edit,
        },
    ));
    try std.testing.expectError(error.Denied, reads.answer(record.List.Out, "record.query", Query{
        .text = "x",
    }));
}

test "ids of one type are noted once, read together, and answered by where they are" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reads: Reads = .{
        .arena = arena,
    };
    const Probe = struct {
        fn settle(typed: *Typed, memory: std.mem.Allocator) Error!void {
            const calls: *u32 = @ptrCast(@alignCast(typed.reader.?));

            std.debug.assert(typed.pending().len > 0);

            calls.* += 1;

            // The first id is there, the second is not.
            for (typed.pending(), 0..) |id, place| {
                try typed.found.put(memory, id, if (place == 0) .{
                    .at = 7,
                } else .{
                    .failed = error.NotFound,
                });
            }

            typed.asked = @intCast(typed.ids.items.len);
        }
    };
    var calls: u32 = 0;
    const typed = try reads.typed_of("shop.item", &Probe.settle);

    typed.reader = &calls;
    try std.testing.expectError(error.NotYet, typed.where(arena, "a"));
    try std.testing.expectError(error.NotYet, typed.where(arena, "b"));
    try std.testing.expectError(error.NotYet, typed.where(arena, "a"));
    try std.testing.expectEqual(@as(usize, 2), typed.ids.items.len);
    try std.testing.expect(reads.waiting());

    var fake: StandIn = .{
        .memory = arena,
    };

    try reads.settle(&fake);

    try std.testing.expectEqual(@as(u32, 1), calls);
    try std.testing.expect(!reads.waiting());
    try std.testing.expectEqual(@as(u32, 7), try typed.where(arena, "a"));
    try std.testing.expectError(error.NotFound, typed.where(arena, "b"));
    try std.testing.expectEqual(typed, try reads.typed_of("shop.item", &Probe.settle));
}
