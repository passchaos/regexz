const std = @import("std");
const regex = @import("../root.zig");

const patterns = [_][]const u8{
    "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?[\\p{L}\\p{M}]+|\\p{N}| ?[^\\s\\p{L}\\p{M}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+",
    "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+",
};
const limits = regex.Limits{ .unicode_perl_space = true };

test "fast branch preserves earlier Unicode punctuation before whitespace" {
    for (patterns) |pattern| {
        var value = try regex.Regex.init(std.testing.allocator, pattern, limits);
        defer value.deinit();
        var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, limits);
        defer workspace.deinit();
        for ([_][]const u8{ " ¤", " €", " 🙂", " 。", " ¤\r\n" }) |input| {
            const match = (try workspace.find(input, 0)).?;
            try std.testing.expectEqual(@as(usize, 0), match.start);
            try std.testing.expectEqual(input.len, match.end);
        }
        const input = "  ¤";
        const first = (try workspace.find(input, 0)).?;
        try std.testing.expectEqual(@as(usize, 1), first.end);
        const second = (try workspace.find(input, first.end)).?;
        try std.testing.expectEqual(@as(usize, 1), second.start);
        try std.testing.expectEqual(input.len, second.end);
    }
}

test "fast branch whitespace lookahead removes a complete UTF8 scalar" {
    for (patterns) |pattern| {
        var value = try regex.Regex.init(std.testing.allocator, pattern, limits);
        defer value.deinit();
        var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, limits);
        defer workspace.deinit();
        for ([_][]const u8{ "  \u{2003}word", "\t \u{00A0}word", "  \u{3000}word", "  \u{202F}word" }) |input| {
            const first = (try workspace.find(input, 0)).?;
            try std.testing.expectEqual(@as(usize, 0), first.start);
            try std.testing.expectEqual(@as(usize, 2), first.end);
            try std.testing.expect(std.unicode.utf8ValidateSlice(input[first.start..first.end]));
            const second = (try workspace.find(input, first.end)).?;
            try std.testing.expectEqual(@as(usize, 2), second.start);
            try std.testing.expectEqual(input.len, second.end);
        }
    }
}
