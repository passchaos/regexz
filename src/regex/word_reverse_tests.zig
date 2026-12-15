const std = @import("std");
const regex = @import("../root.zig");
const gpa = std.testing.allocator;
const limits = regex.Limits{ .unicode_perl_classes = true, .max_execution_steps = 512, .linear_fallback = false };

const Case = struct {
    pattern: []const u8,
    input: []const u8,
    from: usize,
    span: ?[2]usize,
    capture: ?[]const u8 = null,
};

fn check(case: Case) !void {
    var value = try regex.Regex.init(gpa, case.pattern, limits);
    defer value.deinit();
    try std.testing.expect(value.program.extended);
    var captures = try regex.Captures.init(gpa, value.program);
    defer captures.deinit(gpa);
    const public = try value.findFrom(gpa, case.input, case.from, &captures);
    const span: ?[2]usize = if (public) |match| .{ match.start, match.end } else null;
    try std.testing.expectEqual(case.span, span);
    if (case.capture) |capture| try std.testing.expectEqualStrings(capture, captures.group(case.input, 1).?);

    var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, limits);
    defer workspace.deinit();
    const direct = try workspace.find(case.input, case.from);
    const direct_span: ?[2]usize = if (direct) |match| .{ match.start, match.end } else null;
    try std.testing.expectEqual(case.span, direct_span);
    if (public) |match| try std.testing.expectEqualSlices(usize, match.slots, direct.?.slots);
}

test "extended word reverse public Unicode offsets do not decode future bytes" {
    for ([_]Case{
        .{ .pattern = "\\b", .input = "é", .from = 1, .span = .{ 2, 2 } },
        .{ .pattern = "\\B", .input = "é", .from = 1, .span = .{ 1, 1 } },
        .{ .pattern = "\\b{start}", .input = "é", .from = 1, .span = null },
        .{ .pattern = "\\b{end}", .input = "é", .from = 1, .span = .{ 2, 2 } },
        .{ .pattern = "\\B{start}", .input = "é", .from = 1, .span = .{ 1, 1 } },
        .{ .pattern = "\\B{end}", .input = "é", .from = 1, .span = .{ 1, 1 } },
        .{ .pattern = "[[:<:]]", .input = "é", .from = 1, .span = null },
        .{ .pattern = "[[:>:]]", .input = "é", .from = 1, .span = .{ 2, 2 } },
        .{ .pattern = "(\\b)", .input = "é", .from = 1, .span = .{ 2, 2 }, .capture = "" },
        .{ .pattern = "\\b", .input = "猫", .from = 1, .span = .{ 3, 3 } },
        .{ .pattern = "\\b", .input = "猫", .from = 2, .span = .{ 3, 3 } },
        .{ .pattern = "\\B", .input = "猫", .from = 2, .span = .{ 2, 2 } },
        .{ .pattern = "\\b", .input = "𐐀", .from = 1, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "𐐀", .from = 2, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "𐐀", .from = 3, .span = .{ 4, 4 } },
        .{ .pattern = "\\b{start}", .input = "𐐀", .from = 2, .span = null },
        .{ .pattern = "\\b{end}", .input = "𐐀", .from = 2, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "😀", .from = 1, .span = null },
        .{ .pattern = "\\B", .input = "😀", .from = 1, .span = .{ 1, 1 } },
        .{ .pattern = "\\b", .input = "éz", .from = 1, .span = .{ 3, 3 } },
        .{ .pattern = "\\b", .input = "é z", .from = 1, .span = .{ 2, 2 } },
    }) |case| try check(case);
}

test "extended word reverse raw consuming atoms retain prefix-only Unicode context" {
    for ([_]Case{
        .{ .pattern = "(\\C)\\b", .input = "é", .from = 0, .span = null },
        .{ .pattern = "(\\C)\\B", .input = "é", .from = 0, .span = .{ 0, 1 }, .capture = "\xc3" },
        .{ .pattern = "(\\C{2})\\b", .input = "é", .from = 0, .span = .{ 0, 2 }, .capture = "é" },
        .{ .pattern = "(\\C{2})\\b{end}", .input = "é", .from = 0, .span = .{ 0, 2 }, .capture = "é" },
        .{ .pattern = "(\\C{2})\\B{start}", .input = "é", .from = 0, .span = .{ 0, 2 }, .capture = "é" },
        .{ .pattern = "(\\C{2})\\b", .input = "猫", .from = 0, .span = null },
        .{ .pattern = "(\\C{3})\\b", .input = "猫", .from = 0, .span = .{ 0, 3 }, .capture = "猫" },
    }) |case| try check(case);
}

test "extended word reverse bounds continuation recovery to four preceding bytes" {
    for ([_]Case{
        .{ .pattern = "\\b", .input = "b\x80", .from = 2, .span = .{ 2, 2 } },
        .{ .pattern = "\\b{end}", .input = "b\x80", .from = 2, .span = .{ 2, 2 } },
        .{ .pattern = "\\B", .input = "b\x80", .from = 2, .span = null },
        .{ .pattern = "\\b", .input = "b\x80\x80\x80", .from = 4, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "b\x80\x80\x80\x80", .from = 5, .span = null },
        .{ .pattern = "\\B", .input = "b\x80\x80\x80\x80", .from = 5, .span = .{ 5, 5 } },
        .{ .pattern = "\\b{end}", .input = "b\x80\x80\x80\x80", .from = 5, .span = null },
        .{ .pattern = "\\B{end}", .input = "b\x80\x80\x80\x80", .from = 5, .span = .{ 5, 5 } },
        .{ .pattern = "\\b", .input = "é\x80\x80", .from = 4, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "é\x80\x80\x80", .from = 5, .span = null },
    }) |case| try check(case);
    const input = "b" ++ ("\x80" ** 4096);
    try check(.{ .pattern = "\\b", .input = input, .from = input.len, .span = null });
    try check(.{ .pattern = "\\B", .input = input, .from = input.len, .span = .{ input.len, input.len } });
}

test "extended word reverse valid UTF8 boundary offsets agree with PCRE" {
    // These valid UTF-8 offsets were checked with PCRE2_UTF | PCRE2_UCP.
    // Mid-rune offsets above use the library's raw-offset search API; PCRE
    // itself rejects those offsets before evaluating an assertion.
    for ([_]Case{
        .{ .pattern = "\\b", .input = "é", .from = 0, .span = .{ 0, 0 } },
        .{ .pattern = "\\b", .input = "é", .from = 2, .span = .{ 2, 2 } },
        .{ .pattern = "\\B", .input = "é", .from = 0, .span = null },
        .{ .pattern = "\\B", .input = "é", .from = 2, .span = null },
        .{ .pattern = "[[:<:]]", .input = "é", .from = 0, .span = .{ 0, 0 } },
        .{ .pattern = "[[:<:]]", .input = "é", .from = 2, .span = null },
        .{ .pattern = "[[:>:]]", .input = "é", .from = 0, .span = .{ 2, 2 } },
        .{ .pattern = "\\B", .input = "éz", .from = 0, .span = .{ 2, 2 } },
        .{ .pattern = "\\b", .input = "éz", .from = 2, .span = .{ 3, 3 } },
        .{ .pattern = "[[:>:]]", .input = "éz", .from = 2, .span = .{ 3, 3 } },
        .{ .pattern = "\\b", .input = "é z", .from = 2, .span = .{ 2, 2 } },
        .{ .pattern = "[[:<:]]", .input = "é z", .from = 2, .span = .{ 3, 3 } },
        .{ .pattern = "[[:>:]]", .input = "é z", .from = 3, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "𐐀α", .from = 4, .span = .{ 6, 6 } },
        .{ .pattern = "\\B", .input = "𐐀α", .from = 4, .span = .{ 4, 4 } },
        .{ .pattern = "\\b", .input = "a😀b", .from = 1, .span = .{ 1, 1 } },
        .{ .pattern = "\\B", .input = "a😀b", .from = 1, .span = null },
        .{ .pattern = "\\b", .input = "", .from = 0, .span = null },
        .{ .pattern = "\\B", .input = "", .from = 0, .span = .{ 0, 0 } },
    }) |case| try check(case);
}
