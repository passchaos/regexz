const std = @import("std");
const model = @import("model.zig");
const native = @import("native_assertions.zig");
const types = @import("native_types.zig");

fn check(kind: types.Kind, input: []const u8, offset: usize, expected: bool) !void {
    try std.testing.expectEqual(expected, native.evaluate(.{ .kind = kind }, null, input, offset));
}

test "native assertions retain BOF EOF and reject positions beyond the subject" {
    inline for (std.meta.tags(types.Kind)) |kind| {
        const empty_expected = switch (kind) {
            .word_boundary_ascii, .word_boundary_unicode => false,
            else => true,
        };
        try check(kind, "", 0, empty_expected);
        try check(kind, "", 1, false);
        try check(kind, "a", 2, false);
        try check(kind, "a", std.math.maxInt(usize), false);
    }
    try check(.start_text, "x\nfoo", 0, true);
    try check(.start_text, "x\nfoo", 2, false);
    try check(.end_text, "foo\n", 3, false);
    try check(.end_text, "foo\n", 4, true);
    try check(.word_boundary_ascii, "a", 1, true);
    try check(.word_boundary_unicode, "a", 1, true);
    try check(.not_word_boundary_unicode, "a", 1, false);
    try check(.not_word_boundary_unicode, " ", 1, true);
}

test "native normal line anchors recognize every byte terminator" {
    for (0..256) |raw| {
        const terminator: u8 = @intCast(raw);
        const input = [_]u8{ terminator ^ 0x55, terminator, terminator ^ 0xaa, terminator };
        for (0..input.len + 1) |offset| {
            try std.testing.expectEqual(offset == 0 or offset == 2 or offset == 4, native.evaluate(.{
                .kind = .start_line,
                .terminator = terminator,
            }, null, &input, offset));
            try std.testing.expectEqual(offset == 1 or offset == 3 or offset == 4, native.evaluate(.{
                .kind = .end_line,
                .terminator = terminator,
            }, null, &input, offset));
        }
    }
    // Default LF does not treat bare CR as a line ending.
    try check(.start_line, "a\rb", 2, false);
    try check(.end_line, "a\rb", 1, false);
    try check(.start_line, "a\nb", 2, true);
    try check(.end_line, "a\nb", 1, true);
}

test "native CRLF anchors include bare CR LF and never split a pair" {
    const input = "a\r\nb\rc\nd";
    for (0..256) |raw| {
        const terminator: u8 = @intCast(raw);
        for (0..input.len + 1) |offset| {
            try std.testing.expectEqual(offset == 0 or offset == 3 or offset == 5 or offset == 7, native.evaluate(.{
                .kind = .start_crlf,
                .terminator = terminator,
            }, null, input, offset));
            try std.testing.expectEqual(offset == 1 or offset == 4 or offset == 6 or offset == 8, native.evaluate(.{
                .kind = .end_crlf,
                .terminator = terminator,
            }, null, input, offset));
        }
    }
    for ([_][]const u8{ "\r\n", "\r", "\n" }) |subject| {
        try check(.start_crlf, subject, 0, true);
        try check(.end_crlf, subject, 0, true);
        try check(.start_crlf, subject, subject.len, true);
        try check(.end_crlf, subject, subject.len, true);
    }
    try check(.start_crlf, "\r\n", 1, false);
    try check(.end_crlf, "\r\n", 1, false);
    try check(.start_crlf, "x\x00y", 2, false);
    try check(.end_crlf, "x\x00y", 1, false);
}

test "native word assertions match pinned RG16 malformed byte offsets" {
    // Independent RG16 16.0.0 / regex-automata 0.4.19 queries used
    // \A(?s-u:.{offset})ASSERT against each original bytes subject.
    // These 496 calls include consumed prefixes so EOF assertions remain
    // observable through ripgrep's printer. Bits follow this kind order.
    const kinds = [_]types.Kind{
        .word_boundary_ascii,
        .not_word_boundary_ascii,
        .word_boundary_unicode,
        .not_word_boundary_unicode,
        .word_start_half_ascii,
        .word_end_half_ascii,
        .word_start_half_unicode,
        .word_end_half_unicode,
    };
    const Case = struct { input: []const u8, masks: []const u8 };
    const cases = [_]Case{
        .{ .input = "a foo!", .masks = &.{ 0x55, 0xa5, 0x55, 0x0a, 0x0a, 0xa5, 0xfa } },
        .{ .input = "éé", .masks = &.{ 0x76, 0x32, 0x3a, 0x32, 0xb6 } },
        .{ .input = "\xffa\xff", .masks = &.{ 0x72, 0x15, 0x25, 0xb2 } },
        .{ .input = " \x80foo ", .masks = &.{ 0xfa, 0x72, 0x55, 0x0a, 0x0a, 0xa5, 0xfa } },
        .{ .input = "a\x80foo ", .masks = &.{ 0x55, 0x25, 0x19, 0x0a, 0x0a, 0xa5, 0xfa } },
        .{ .input = "\x80a\x80", .masks = &.{ 0x72, 0x15, 0x25, 0xb6 } },
        .{ .input = "é", .masks = &.{ 0x76, 0x32, 0xb6 } },
        .{ .input = "©", .masks = &.{ 0xfa, 0x32, 0xfa } },
        .{ .input = " \x80\x80\x80x", .masks = &.{ 0xfa, 0x72, 0x72, 0x72, 0x55, 0xa5 } },
        .{ .input = " \x80\x80\x80\x80x", .masks = &.{ 0xfa, 0x72, 0x72, 0x72, 0x72, 0x15, 0xa5 } },
        .{ .input = "a\xc3b", .masks = &.{ 0x55, 0x25, 0x15, 0xa5 } },
        .{ .input = "\xed\xa0\x80a", .masks = &.{ 0x72, 0x32, 0x32, 0x15, 0xa5 } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.input.len + 1, case.masks.len);
        for (case.masks, 0..) |mask, offset| {
            for (kinds, 0..) |kind, bit| {
                const expected = mask & (@as(u8, 1) << @intCast(bit)) != 0;
                try check(kind, case.input, offset, expected);
            }
        }
    }
}

test "native reverse predicates retain bounded trailing continuation semantics" {
    // The original Zg byte reverse suite's sixteen prefixes, checked with
    // 48 independent RG16 queries at prefix.len in prefix ++ "foo ".
    // Bit 0: Unicode start-half, bit 1: Unicode b, bit 2: Unicode B.
    const Case = struct { prefix: []const u8, mask: u3 };
    const cases = [_]Case{
        .{ .prefix = "\x80", .mask = 2 },
        .{ .prefix = " \x80", .mask = 3 },
        .{ .prefix = "!\xbf", .mask = 3 },
        .{ .prefix = " \x80\x80", .mask = 3 },
        .{ .prefix = " \x80\x80\x80", .mask = 3 },
        .{ .prefix = " \x80\x80\x80\x80", .mask = 2 },
        .{ .prefix = "a\x80", .mask = 4 },
        .{ .prefix = "_\x80\x80", .mask = 4 },
        .{ .prefix = "©\x80", .mask = 3 },
        .{ .prefix = "©\x80\x80", .mask = 3 },
        .{ .prefix = "©\x80\x80\x80", .mask = 2 },
        .{ .prefix = "猫\x80", .mask = 4 },
        .{ .prefix = "\u{e000}\x80", .mask = 3 },
        .{ .prefix = "\u{e000}\x80\x80", .mask = 2 },
        .{ .prefix = "\u{f0000}\x80", .mask = 2 },
        .{ .prefix = " \xff\x80", .mask = 2 },
    };
    var storage: [32]u8 = undefined;
    for (cases) |case| {
        std.mem.copyForwards(u8, storage[0..case.prefix.len], case.prefix);
        std.mem.copyForwards(u8, storage[case.prefix.len..][0..4], "foo ");
        const input = storage[0 .. case.prefix.len + 4];
        try check(.word_start_half_unicode, input, case.prefix.len, case.mask & 1 != 0);
        try check(.word_boundary_unicode, input, case.prefix.len, case.mask & 2 != 0);
        try check(.not_word_boundary_unicode, input, case.prefix.len, case.mask & 4 != 0);
    }
}

test "native Unicode assertions do not split valid scalars" {
    for ([_][]const u8{ "é", "猫", "\u{10400}", "\u{e000}", "\u{f0000}" }) |input| {
        for (1..input.len) |offset| {
            try check(.word_boundary_unicode, input, offset, false);
            try check(.not_word_boundary_unicode, input, offset, false);
            try check(.word_start_half_unicode, input, offset, false);
            try check(.word_end_half_unicode, input, offset, false);
            // ASCII boundaries inspect the actual adjacent continuation bytes.
            try check(.word_boundary_ascii, input, offset, false);
            try check(.not_word_boundary_ascii, input, offset, true);
            try check(.word_start_half_ascii, input, offset, true);
            try check(.word_end_half_ascii, input, offset, true);
        }
    }
}

test "native Unicode words use Alphabetic marks decimal numbers connectors and join controls" {
    for ([_][]const u8{
        "é",
        "猫",
        "\u{10400}", "\u{2160}", // Alphabetic, including Nl.
        "\u{301}", "\u{903}", "\u{20dd}", // Mn, Mc, Me.
        "\u{660}", "\u{1d7ce}", // Nd, including supplementary digits.
        "\u{203f}", "\u{200c}", "\u{200d}", // Pc and Join_Control.
    }) |input| {
        try check(.word_boundary_unicode, input, 0, true);
        try check(.word_boundary_unicode, input, input.len, true);
        try check(.not_word_boundary_unicode, input, 0, false);
        try check(.word_end_half_unicode, input, 0, false);
        try check(.word_start_half_unicode, input, input.len, false);
        try check(.word_boundary_ascii, input, 0, false);
        try check(.word_boundary_ascii, input, input.len, false);
    }
    // No (superscripts/fractions), punctuation, symbols and natural PUA
    // retain their actual properties; the old PCRE L/N/Mn/Pc set differs.
    for ([_][]const u8{ "\u{b2}", "\u{bc}", "©", "\u{200b}", "\u{e000}", "\u{f0000}" }) |input| {
        try check(.word_boundary_unicode, input, 0, false);
        try check(.word_boundary_unicode, input, input.len, false);
        try check(.not_word_boundary_unicode, input, 0, true);
        try check(.not_word_boundary_unicode, input, input.len, true);
        try check(.word_end_half_unicode, input, 0, true);
        try check(.word_start_half_unicode, input, input.len, true);
    }
}

test "native Unicode word overrides preserve materialized Set membership" {
    const ranges = [_]model.Range{
        .{ .first = '-', .last = '-' },
        .{ .first = 0xe000, .last = 0xe000 },
    };
    const word_set: model.Set = .{ .ranges = &ranges, .ascii = .{ @as(u64, 1) << '-', 0 } };
    try std.testing.expect(native.evaluate(.{ .kind = .word_boundary_unicode }, word_set, "-", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .word_boundary_unicode }, word_set, "\u{e000}", 0));
    try std.testing.expect(!native.evaluate(.{ .kind = .word_boundary_unicode }, word_set, "a", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .not_word_boundary_unicode }, word_set, "a", 0));
    try std.testing.expect(!native.evaluate(.{ .kind = .word_end_half_unicode }, word_set, "-", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .word_end_half_unicode }, word_set, "é", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .word_start_half_unicode }, word_set, "é", 2));
    // ASCII assertions always keep Rust's byte set even with an override.
    try std.testing.expect(!native.evaluate(.{ .kind = .word_boundary_ascii }, word_set, "-", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .word_boundary_ascii }, word_set, "a", 0));
    const ascii_only: model.Set = .{ .ranges = &.{.{ .first = 'a', .last = 'a' }}, .ascii = .{ 0, @as(u64, 1) << ('a' - 64) }, .ascii_only = true };
    try std.testing.expect(!native.evaluate(.{ .kind = .word_boundary_unicode }, ascii_only, "é", 0));
    try std.testing.expect(native.evaluate(.{ .kind = .word_boundary_unicode }, ascii_only, "a", 0));
}

test "native half boundaries retry same start and do not inspect pattern endpoint words" {
    const input = "foo -2 bar";
    for ([_]types.Kind{ .word_start_half_ascii, .word_start_half_unicode }) |kind| {
        try check(kind, input, 4, true);
    }
    for ([_]types.Kind{ .word_end_half_ascii, .word_end_half_unicode }) |kind| {
        // The shorter '-' alternative fails; '-2' succeeds at the same start.
        try check(kind, input, 5, false);
        try check(kind, input, 6, true);
    }
    try check(.word_start_half_unicode, input, 4, true);
    try check(.word_start_half_unicode, " \xff ", 1, true);
    try check(.word_end_half_unicode, " \xff ", 2, true);
    try check(.word_start_half_unicode, "é-2 ", 2, false);
    try check(.word_start_half_ascii, "é-2 ", 2, true);
    try check(.word_end_half_unicode, " -2é", 3, false);
    try check(.word_end_half_ascii, " -2é", 3, true);
}

fn nextAssertion(input: []const u8, from: usize, kind: types.Kind) ?usize {
    if (from > input.len) return null;
    var offset = from;
    while (true) : (offset += 1) {
        if (native.evaluate(.{ .kind = kind }, null, input, offset)) return offset;
        if (offset == input.len) return null;
    }
}

test "native searches from offsets retain the original prefix and physical EOF" {
    const input = "a foo!";
    // Offset 1 ends 'a'; offset 2 starts 'foo'. Both satisfy b, so an
    // inclusive search from 1 must keep the earlier end-word boundary.
    try std.testing.expectEqual(@as(?usize, 1), nextAssertion(input, 1, .word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, 2), nextAssertion(input, 2, .word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, 5), nextAssertion(input, 3, .word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion(input, 6, .word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, 6), nextAssertion(input, 6, .not_word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion(input, 1, .start_text));
    try std.testing.expectEqual(@as(?usize, 6), nextAssertion(input, 1, .end_text));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion(input, 7, .end_text));
    // Slicing at from would invent a new BOF boundary within the word.
    try check(.word_boundary_unicode, input, 3, false);
    try check(.word_boundary_unicode, input[3..], 0, true);
    try std.testing.expectEqual(@as(?usize, 2), nextAssertion("©", 1, .word_start_half_unicode));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion("é", 1, .word_start_half_unicode));
    try std.testing.expectEqual(@as(?usize, 2), nextAssertion("\xff ", 1, .word_start_half_unicode));
    // The middle of adjacent Unicode words is B; continuation positions
    // satisfy neither b nor B. Searches from these positions reach EOF b.
    for (1..4) |from| {
        try std.testing.expectEqual(@as(?usize, 4), nextAssertion("éé", from, .word_boundary_unicode));
    }
    try std.testing.expectEqual(@as(?usize, 2), nextAssertion("éé", 1, .not_word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion("éé", 3, .not_word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, 4), nextAssertion("éé", 4, .word_boundary_unicode));
    try std.testing.expectEqual(@as(?usize, null), nextAssertion("éé", 5, .word_boundary_unicode));
}

test "native assertion API has no allocator error or mutable workspace" {
    const Expected = fn (types.Assertion, ?model.Set, []const u8, usize) bool;
    try std.testing.expect(@TypeOf(native.evaluate) == Expected);
    // A repeated constant subject covers every byte position and the first
    // Unicode lookup; no prepared set, cache or initialization is required.
    // The eight word-kind counts come from 112 independent RG16 calls on
    // the second repetition, plus its EOF, scaled to 256 repetitions.
    const input = " \u{e000}é\x80\xff_\u{200d} " ** 256;
    const expected = [_]usize{ 1, 1, 1, 1, 1, 1, 512, 2817, 1280, 769, 3073, 3073, 769, 769 };
    var counts = [_]usize{0} ** expected.len;
    for (0..input.len + 1) |offset| {
        inline for (std.meta.tags(types.Kind), 0..) |kind, index| {
            const value: types.Assertion = .{ .kind = kind };
            counts[index] += @intFromBool(native.evaluate(value, null, input, offset));
        }
    }
    try std.testing.expectEqualSlices(usize, &expected, &counts);
}
