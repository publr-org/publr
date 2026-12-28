//! `publr find <what you want to do>`: the five commands and guide entries that fit a task
//! best, for an agent to start from instead of reading every `--help`. Read here, from the
//! operations themselves (installed plugins' included), the words they declare for it
//! (`find_words`, a plugin's `Find:` line) and the guide `publr agents` prints. No model and
//! no outside call: plain matching of words, ranked by where they matched.
const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("../../sdk.zig");
const hint = @import("../../publr/hint.zig");
const words_of_text = @import("find/words.zig");

const Words = words_of_text.Words;
const stem = words_of_text.stem;
const stop_word = words_of_text.stop_word;

pub const Error = error{ WriteFailed, OutOfMemory };

/// How many matches it answers.
pub const matches_max: u32 = 5;
/// The longest guide entry it answers, cut at a line's end past it.
pub const entry_len_max: u32 = 900;
/// How much more a document counts when one of its find words' phrases is the whole query.
const phrase_bonus: f32 = 1.5;
/// The words of a query it reads.
pub const query_words_max: u32 = 32;

/// The guide `publr agents` prints; the browser build carries none.
pub const guide = if (builtin.os.tag == .wasi) "" else @embedFile("agents_guide");

pub const usage =
    \\Usage: publr find <what you want to do>
    \\
    \\The five commands and guide entries that fit the task best, as JSON, best first:
    \\core's, the installed plugins' and the guide's (`publr agents`). Describe the action
    \\and what it is on, in plain words and in English (translate your person's words): it
    \\matches English words only. `publr find "group posts into categories"`. Then run
    \\`publr <namespace> <verb> --help` on the command it found.
    \\
;

/// Said on stderr when nothing matched; the answer on stdout stays `[]`.
pub const nothing_found =
    \\publr find: nothing matched. Describe the task in English, the action and what it is
    \\on ("add a price field to products"): find matches English words only, so translate
    \\your person's words. Or pick from the guide's topics: `publr agents topics`.
    \\
;

/// One thing a query can find.
pub const Document = struct {
    /// `taxonomy create`; empty for a guide entry.
    command: []const u8 = "",
    /// A guide entry's title: `Taxonomies`; empty for a command.
    guide: []const u8 = "",
    summary: []const u8 = "",
    details: []const u8 = "",
    words: []const u8 = "",
};

pub const Match = struct {
    document: Document,
    score: f32,
};

/// Every command and guide entry, the installed plugins' operations included.
pub fn documents(
    comptime SDK: type,
    arena: std.mem.Allocator,
    sandboxed: ?*const sdk.sandboxed_plugins.SandboxedPlugins,
    text: []const u8,
) Error![]const Document {
    @setEvalBranchQuota(SDK.operations.len * 4096);

    var list: std.ArrayList(Document) = .empty;

    inline for (SDK.operations) |Operation| {
        const operator = @hasDecl(Operation, "operator_only") and Operation.operator_only;
        const plugins = @hasDecl(Operation, "plugins_only") and Operation.plugins_only;

        if (!operator and !plugins) {
            try list.append(arena, .{
                .command = comptime sdk.operation.namespace(Operation.name) ++ " " ++
                    sdk.operation.verb(Operation.name),
                .summary = Operation.description,
                .details = if (@hasDecl(Operation, "details")) Operation.details else "",
                .words = comptime hint.find_words(Operation),
            });
        }
    }

    if (sandboxed) |installed| {
        for (installed.manifests()) |manifest| {
            for (manifest.operations) |operation| {
                const dot = std.mem.lastIndexOfScalar(u8, operation.name, '.') orelse continue;

                try list.append(arena, .{
                    .command = try std.fmt.allocPrint(arena, "{s} {s}", .{
                        operation.name[0..dot],
                        operation.name[dot + 1 ..],
                    }),
                    .summary = operation.description,
                    .details = operation.details,
                    .words = operation.find_words,
                });
            }
        }
    }

    try @import("find/guide.zig").entries(arena, text, &list);

    return list.items;
}

/// The best matches for a query, best first, at most `matches_max`.
pub fn rank(
    arena: std.mem.Allocator,
    all: []const Document,
    query: []const u8,
) Error![]const Match {
    const index = try Index.init(arena, all);

    return index.rank(arena, query);
}

/// The documents' words, read once: for each, the documents that hold it and how much the best
/// field it is in weighs. Queries look words up here instead of reading every text again.
pub const Index = struct {
    all: []const Document,
    words: std.StringArrayHashMapUnmanaged(std.ArrayList(Held)),

    const Held = struct {
        document: u32,
        weight: f32,
    };

    pub fn init(arena: std.mem.Allocator, all: []const Document) Error!Index {
        std.debug.assert(all.len <= std.math.maxInt(u32));

        var index: Index = .{
            .all = all,
            .words = .empty,
        };

        for (all, 0..) |document, at| {
            const number: u32 = @intCast(at);

            try index.read(arena, number, document.command, 8);
            try index.read(arena, number, document.guide, 6);
            try index.read(arena, number, document.words, 6);
            try index.read(arena, number, document.summary, 5);
            try index.read(arena, number, document.details, 1);
        }

        return index;
    }

    /// One field's words, each kept at the weight of the best field that holds it.
    fn read(
        index: *Index,
        arena: std.mem.Allocator,
        document: u32,
        text: []const u8,
        weight: f32,
    ) Error!void {
        std.debug.assert(weight > 0);

        var each = Words.init(text);

        while (each.next()) |raw| {
            const word = stem(raw);
            const entry = try index.words.getOrPut(arena, word);

            if (!entry.found_existing) {
                entry.key_ptr.* = try arena.dupe(u8, word);
                entry.value_ptr.* = .empty;
            }

            const held = entry.value_ptr;

            // Documents are read in order, so this one is the last there if it is there.
            if (held.items.len > 0 and held.items[held.items.len - 1].document == document) {
                const last = &held.items[held.items.len - 1];
                last.weight = @max(last.weight, weight);
            } else {
                try held.append(arena, .{
                    .document = document,
                    .weight = weight,
                });
            }
        }
    }

    pub fn rank(
        index: *const Index,
        arena: std.mem.Allocator,
        query: []const u8,
    ) Error![]const Match {
        const words = try words_of(arena, query);
        const scores = try arena.alloc(f32, index.all.len);
        // How many of the query's words each document holds.
        const holding = try arena.alloc(u32, index.all.len);
        const best = try arena.alloc(f32, index.all.len);

        @memset(scores, 0);
        @memset(holding, 0);

        for (words) |word| {
            index.weigh(word, best);

            const rarity = rarity_of(best);

            for (best, scores, holding) |weight, *score, *count| {
                score.* += weight * rarity;
                count.* += @intFromBool(weight > 0);
            }
        }

        var found: std.ArrayList(Match) = .empty;

        for (index.all, scores, holding) |document, score, count| {
            if (score == 0) {
                continue;
            }

            const whole = words.len > 1 and count == words.len and
                phrase_holds(document.words, words);

            try found.append(arena, .{
                .document = document,
                .score = if (whole) score * phrase_bonus else score,
            });
        }

        std.mem.sort(Match, found.items, {}, better);

        return found.items[0..@min(found.items.len, matches_max)];
    }

    /// How well a query word matches each document: its best field's weight, a whole word
    /// counting more than the start of one.
    fn weigh(index: *const Index, word: []const u8, best: []f32) void {
        std.debug.assert(best.len == index.all.len);
        @memset(best, 0);

        for (index.words.keys(), index.words.values()) |its, held| {
            const how = likeness(its, word);

            if (how == 0) {
                continue;
            }

            for (held.items) |one| {
                best[one.document] = @max(best[one.document], how * one.weight);
            }
        }
    }
};

/// The words of a query that say something, as the index holds them.
fn words_of(arena: std.mem.Allocator, query: []const u8) Error![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var each = Words.init(query);

    std.debug.assert(each.at == 0);

    while (each.next()) |word| {
        if (words.items.len == query_words_max) break;
        // A letter alone (the `s` of `site's`) says nothing.
        if (word.len < 2 or stop_word(word)) continue;

        try words.append(arena, try arena.dupe(u8, stem(word)));
    }

    return words.items;
}

/// 1 for the word itself, 0.6 for one that starts with it, else 0.
fn likeness(its: []const u8, word: []const u8) f32 {
    std.debug.assert(word.len > 0);

    if (!std.mem.startsWith(u8, its, word)) {
        return 0;
    }

    if (its.len == word.len) {
        return 1;
    }

    return if (word.len >= 3) 0.6 else 0;
}

/// Whether one of the find words' phrases, which commas part, holds every word of the query:
/// `update a record` is `record save`, though `content_type update` has the word in its name.
fn phrase_holds(text: []const u8, query: []const []const u8) bool {
    std.debug.assert(query.len > 0);

    var phrases = std.mem.splitScalar(u8, text, ',');

    while (phrases.next()) |phrase| {
        for (query) |word| {
            if (!holds(phrase, word)) break;
        } else {
            return true;
        }
    }

    return false;
}

fn holds(phrase: []const u8, word: []const u8) bool {
    std.debug.assert(word.len > 0);

    var each = Words.init(phrase);

    while (each.next()) |raw| {
        if (std.mem.eql(u8, stem(raw), word)) {
            return true;
        }
    }

    return false;
}

/// How much a query word counts: more the fewer documents hold it, so `currencies` outweighs
/// `set`, which a dozen commands' names hold.
fn rarity_of(best: []const f32) f32 {
    var holding: u32 = 0;

    for (best) |weight| {
        holding += @intFromBool(weight > 0);
    }

    if (holding == 0) {
        return 0;
    }

    const total: f32 = @floatFromInt(best.len);
    const rarity = 1 + @log(total / @as(f32, @floatFromInt(holding)));

    std.debug.assert(rarity >= 1);

    return rarity;
}

fn better(_: void, left: Match, right: Match) bool {
    std.debug.assert(left.score > 0 and right.score > 0);

    if (left.score != right.score) {
        return left.score > right.score;
    }

    // A command before a guide entry: it can be run.
    return left.document.command.len > right.document.command.len;
}

/// The matches as JSON, one per line: a command with its summary and how to read its help,
/// a guide entry with its text.
pub fn print(found: []const Match, out: *std.Io.Writer) Error!void {
    std.debug.assert(found.len <= matches_max);

    out.writeAll("[") catch return error.WriteFailed;

    for (found, 0..) |match, index| {
        out.writeAll(if (index == 0) "\n  " else ",\n  ") catch return error.WriteFailed;

        const document = match.document;

        if (document.command.len > 0) {
            std.json.Stringify.value(.{
                .command = document.command,
                .summary = document.summary,
            }, .{}, out) catch return error.WriteFailed;
        } else {
            std.json.Stringify.value(.{
                .guide = document.guide,
                .text = document.details,
            }, .{}, out) catch return error.WriteFailed;
        }
    }

    out.writeAll(if (found.len == 0) "]\n" else "\n]\n") catch return error.WriteFailed;
}

test {
    _ = @import("find/guide.zig");
}
