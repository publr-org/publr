//! The words of a text as `publr find` compares them: lower case, their plural ending taken
//! off, and which of them say nothing.
const std = @import("std");

/// A longer word is cut here.
const word_len_max: u32 = 48;

/// Words in lower case: letters and digits, split on everything else (`content_type` is two).
pub const Words = struct {
    text: []const u8,
    at: usize = 0,
    buffer: [word_len_max]u8 = undefined,

    pub fn init(text: []const u8) Words {
        return .{
            .text = text,
        };
    }

    pub fn next(words: *Words) ?[]u8 {
        std.debug.assert(words.at <= words.text.len);

        while (words.at < words.text.len and !std.ascii.isAlphanumeric(words.text[words.at])) {
            words.at += 1;
        }

        if (words.at == words.text.len) {
            return null;
        }

        var len: usize = 0;

        while (words.at < words.text.len and std.ascii.isAlphanumeric(words.text[words.at])) {
            if (len < words.buffer.len) {
                words.buffer[len] = std.ascii.toLower(words.text[words.at]);
                len += 1;
            }

            words.at += 1;
        }

        return words.buffer[0..len];
    }
};

/// A word with its plural ending taken off, in place: `categories` and `category` are one.
pub fn stem(word: []u8) []u8 {
    std.debug.assert(word.len <= word_len_max);

    if (word.len > 4 and std.mem.endsWith(u8, word, "ies")) {
        word[word.len - 3] = 'y';

        return word[0 .. word.len - 2];
    }

    if (word.len > 3 and std.mem.endsWith(u8, word, "s") and !std.mem.endsWith(u8, word, "ss")) {
        return word[0 .. word.len - 1];
    }

    return word;
}

const stop_words = [_][]const u8{
    "a",    "an",   "the",  "to",   "of",    "for",  "in",   "on",    "and",   "or",
    "is",   "it",   "my",   "i",    "me",    "we",   "our",  "you",   "your",  "with",
    "how",  "do",   "can",  "want", "need",  "into", "from", "by",    "at",    "be",
    "that", "this", "some", "make", "using", "use",  "what", "which", "there", "as",
};

pub fn stop_word(word: []const u8) bool {
    std.debug.assert(stop_words.len > 0);

    for (stop_words) |stop| {
        if (std.mem.eql(u8, stop, word)) {
            return true;
        }
    }

    return false;
}
