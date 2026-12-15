//! Allocation-free Rust assertions over the original subject bytes.
const std = @import("std");
const model = @import("model.zig");
const newline = @import("newline.zig");
pub const Assertion = @import("native_types.zig").Assertion;

const alphabetic = model.unicode.lookupProperty("Alphabetic").?;
const marks = model.unicode.lookup("M").?;
const decimal_numbers = model.unicode.lookup("Nd").?;
const connector_punctuation = model.unicode.lookup("Pc").?;

fn asciiWord(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or byte == '_';
}

fn contains(table: anytype, rune: u21) bool {
    var first: usize = 0;
    var last: usize = table.count;
    while (first < last) {
        const middle = first + (last - first) / 2;
        const range = table.range(middle);
        if (rune < range.first) {
            last = middle;
        } else if (rune > range.last) {
            first = middle + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn unicodeWord(word_set: ?model.Set, rune: ?u21) bool {
    const value = rune orelse return false;
    // The caller's materialized set owns all its membership semantics,
    // including ASCII bitmaps, non-ASCII ranges, folding and complements.
    if (word_set) |set| return set.matches(value);
    if (value < 0x80) return asciiWord(@intCast(value));
    return value == 0x200c or value == 0x200d or contains(alphabetic, value) or
        contains(marks, value) or contains(decimal_numbers, value) or
        contains(connector_punctuation, value);
}

fn runeAt(input: []const u8, offset: usize) ?u21 {
    if (offset >= input.len) return null;
    const length = std.unicode.utf8ByteSequenceLength(input[offset]) catch return null;
    if (length > input.len - offset) return null;
    return std.unicode.utf8Decode(input[offset..][0..length]) catch null;
}

fn runeBefore(input: []const u8, offset: usize) ?u21 {
    if (offset == 0) return null;
    var start = offset - 1;
    const limit = offset -| 4;
    while (start > limit and (input[start] & 0xc0) == 0x80) start -= 1;
    // regex-automata 0.4.19 decode_last decodes only the first scalar in
    // this suffix. It may end before trailing continuation bytes. Restrict
    // decoding to the prefix so a search inside a scalar cannot see ahead.
    return runeAt(input[0..offset], start);
}

/// Evaluate at an absolute byte offset without copying or allocating.
/// Unicode word assertions use Rust's Alphabetic/M/Nd/Pc/Join_Control set
/// when `word_set` is null; a supplied materialized set replaces it.
/// Positions beyond the subject are rejected for every assertion kind.
pub fn evaluate(value: Assertion, word_set: ?model.Set, input: []const u8, offset: usize) bool {
    if (offset > input.len) return false;
    return switch (value.kind) {
        .start_text => offset == 0,
        .end_text => offset == input.len,
        .start_line => offset == 0 or input[offset - 1] == value.terminator,
        .end_line => offset == input.len or input[offset] == value.terminator,
        // Rust R anchors include bare CR and LF and reject the position
        // between a CRLF pair, independently of the configured terminator.
        .start_crlf => offset == 0 or newline.before(input, offset, .anycrlf),
        .end_crlf => offset == input.len or newline.after(input, offset, .anycrlf),
        .word_boundary_ascii, .not_word_boundary_ascii => blk: {
            const before = offset > 0 and asciiWord(input[offset - 1]);
            const after = offset < input.len and asciiWord(input[offset]);
            break :blk if (value.kind == .word_boundary_ascii) before != after else before == after;
        },
        .word_start_half_ascii => offset == 0 or !asciiWord(input[offset - 1]),
        .word_end_half_ascii => offset == input.len or !asciiWord(input[offset]),
        .word_boundary_unicode => unicodeWord(word_set, runeBefore(input, offset)) !=
            unicodeWord(word_set, runeAt(input, offset)),
        .not_word_boundary_unicode => blk: {
            const before = runeBefore(input, offset);
            const after = runeAt(input, offset);
            // Unicode B requires valid outside scalars (or absent sides at
            // BOF/EOF); invalid bytes are not a matching nonword region.
            if ((offset > 0 and before == null) or (offset < input.len and after == null)) break :blk false;
            break :blk unicodeWord(word_set, before) == unicodeWord(word_set, after);
        },
        .word_start_half_unicode => blk: {
            if (offset == 0) break :blk true;
            const before = runeBefore(input, offset) orelse break :blk false;
            break :blk !unicodeWord(word_set, before);
        },
        .word_end_half_unicode => blk: {
            if (offset == input.len) break :blk true;
            const after = runeAt(input, offset) orelse break :blk false;
            break :blk !unicodeWord(word_set, after);
        },
    };
}
