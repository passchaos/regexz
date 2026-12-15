const std = @import("std");
const regex = @import("../root.zig");
const vm = @import("backtrack.zig");
const width = @import("width.zig");
const gpa = std.testing.allocator;
const limits = regex.Limits{ .max_execution_steps = 16384, .linear_fallback = false };

fn expectBehindWidths(workspace: *vm.Workspace, expected: usize) !void {
    const widths = workspace.lookbehind_widths orelse return error.TestUnexpectedResult;
    var found = false;
    for (workspace.program.instructions) |instruction| switch (instruction) {
        .lookaround => |look| if (look.behind) {
            try std.testing.expectEqual(expected, widths[look.child]);
            found = true;
        },
        .conditional_assert => |cond| if (cond.behind) {
            try std.testing.expectEqual(expected, widths[cond.child]);
            found = true;
        },
        .lookbehind_non_atomic => |look| {
            try std.testing.expectEqual(expected, widths[look.child]);
            found = true;
        },
        else => {},
    };
    try std.testing.expect(found);
}

fn compareFind(actual: *vm.Workspace, reference: *vm.Workspace, input: []const u8, from: usize) !void {
    const expected = try reference.find(input, from);
    const found = try actual.find(input, from);
    try std.testing.expectEqual(expected != null, found != null);
    if (expected) |match| {
        try std.testing.expectEqual(match.start, found.?.start);
        try std.testing.expectEqual(match.end, found.?.end);
        try std.testing.expectEqualSlices(usize, match.slots, found.?.slots);
        try std.testing.expectEqual(match.mark, found.?.mark);
    }
}

fn compareScans(program: regex.Program, inputs: []const []const u8) !void {
    var actual = try vm.Workspace.init(gpa, program, limits);
    defer actual.deinit();
    var reference = try vm.Workspace.init(gpa, program, limits);
    defer reference.deinit();
    // Keep the original exhaustive scan as the semantic reference. This
    // also checks the engine's earliest-start capture priority, which differs
    // from PCRE's ordering for some variable-length lookbehind patterns.
    @memset(reference.lookbehind_widths.?, width.unknown);
    for (inputs) |input| {
        for (0..input.len + 2) |from| try compareFind(&actual, &reference, input, from);
        try std.testing.expectEqual(try reference.fullMatch(input), try actual.fullMatch(input));
        try std.testing.expectEqual(try reference.partialMatch(input), try actual.partialMatch(input));
    }
}

test "lookbehind width bounds preserve Unicode negative conditional and capture scans" {
    const inputs = [_][]const u8{ "", "abx", "bcx", "aa猫x", "αx", "aaac", "ababc", "x", "y", "\xffabx", "é\x80x" };
    for ([_]struct { pattern: []const u8, bytes: usize }{
        .{ .pattern = "(?<=(猫))x", .bytes = 3 },
        .{ .pattern = "(?<=([a-z]))x", .bytes = 1 },
        .{ .pattern = "(?<=([\\s\\S]))x", .bytes = 4 },
        .{ .pattern = "(?<=([ab]{1,3}))c", .bytes = 3 },
        .{ .pattern = "(?<=([ab]{1,3}?))c", .bytes = 3 },
        .{ .pattern = "(?<=ab|b)x", .bytes = 2 },
        .{ .pattern = "(?<=(?>ab|cd))x", .bytes = 2 },
        .{ .pattern = "(?<=a(?=bx)b)x", .bytes = 2 },
        .{ .pattern = "(?<!猫)x", .bytes = 3 },
        .{ .pattern = "(?<!狗)x", .bytes = 3 },
        .{ .pattern = "(?(?<=ab)x|y)", .bytes = 2 },
    }) |case| {
        var value = try regex.Regex.init(gpa, case.pattern, limits);
        defer value.deinit();
        var workspace = try vm.Workspace.init(gpa, value.program, limits);
        defer workspace.deinit();
        try expectBehindWidths(&workspace, case.bytes);
        try compareScans(value.program, &inputs);
    }
    // These fixed-width spans/captures also agree with PCRE2 in UTF mode.
    for ([_]struct { pattern: []const u8, input: []const u8, span: ?[2]usize, capture: ?[2]usize = null }{
        .{ .pattern = "(?<=(猫))x", .input = "aa猫x", .span = .{ 5, 6 }, .capture = .{ 2, 5 } },
        .{ .pattern = "(?<=([a-z]))x", .input = "abx", .span = .{ 2, 3 }, .capture = .{ 1, 2 } },
        .{ .pattern = "(?<=([\\s\\S]))x", .input = "αx", .span = .{ 2, 3 }, .capture = .{ 0, 2 } },
        .{ .pattern = "(?<!猫)x", .input = "aa猫x", .span = null },
        .{ .pattern = "(?<!狗)x", .input = "aa猫x", .span = .{ 5, 6 } },
        .{ .pattern = "(?<=ab|b)x", .input = "abx", .span = .{ 2, 3 } },
        .{ .pattern = "(?<=a(?=bx)b)x", .input = "abx", .span = .{ 2, 3 } },
    }) |case| {
        var value = try regex.Regex.init(gpa, case.pattern, limits);
        defer value.deinit();
        var workspace = try vm.Workspace.init(gpa, value.program, limits);
        defer workspace.deinit();
        const found = try workspace.find(case.input, 0);
        const span: ?[2]usize = if (found) |match| .{ match.start, match.end } else null;
        try std.testing.expectEqual(case.span, span);
        if (case.capture) |capture| try std.testing.expectEqualSlices(usize, &capture, found.?.slots[2..4]);
    }
}

test "lookbehind width bounds preserve non-atomic candidate and body backtracking order" {
    for ([_]struct { pattern: []const u8, bytes: usize }{
        .{ .pattern = "(?<*(a{1,3}))\\1c", .bytes = 3 },
        .{ .pattern = "(?<*(a|ab))\\1c", .bytes = 2 },
        .{ .pattern = "(?<*(a{1,3}?))\\1c", .bytes = 3 },
    }) |case| {
        var value = try regex.Regex.init(gpa, case.pattern, limits);
        defer value.deinit();
        var workspace = try vm.Workspace.init(gpa, value.program, limits);
        defer workspace.deinit();
        try expectBehindWidths(&workspace, case.bytes);
        try compareScans(value.program, &.{ "", "aaac", "ababc", "aaaac", "baac", "éaaac", "\xffaaac" });
    }
    var value = try regex.Regex.init(gpa, "(?<*(a{1,3}))\\1c", limits);
    defer value.deinit();
    var workspace = try vm.Workspace.init(gpa, value.program, limits);
    defer workspace.deinit();
    const found = (try workspace.find("aaac", 0)).?;
    try std.testing.expectEqual(@as(usize, 2), found.start);
    try std.testing.expectEqual(@as(usize, 4), found.end);
    try std.testing.expectEqualStrings("a", "aaac"[found.slots[2]..found.slots[3]]);
}

test "lookbehind width bounds retain exhaustive unknown and effectful scans" {
    for ([_][]const u8{
        "(?<=(a+))x",    "(?<=(a?)*?)x", "(?<=(a)\\1)x",     "(?<=\\X)x",
        "(?<=(?*a)a)x",  "(?<=(?C1)a)x", "(?<=a(*ACCEPT))x", "(?<=(?=a*)a)x",
        "(?<*(a+))\\1c",
    }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, limits);
        defer value.deinit();
        var workspace = try vm.Workspace.init(gpa, value.program, limits);
        defer workspace.deinit();
        try expectBehindWidths(&workspace, width.unknown);
        try compareScans(value.program, &.{ "", "aaax", "abx", "aaac", "xx", "\xffax", "éx" });
    }
    const State = struct {
        positions: [16]usize = undefined,
        count: usize = 0,
        fn call(context: ?*anyopaque, _: regex.CalloutSpec, position: usize) regex.CalloutAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(self.count < self.positions.len);
            self.positions[self.count] = position;
            self.count += 1;
            return .proceed;
        }
    };
    var state = State{};
    var options = limits;
    options.callout = .{ .context = &state, .function = State.call };
    var value = try regex.Regex.init(gpa, "\\C{8}(?<=(?C1)a)x", options);
    defer value.deinit();
    var workspace = try vm.Workspace.init(gpa, value.program, options);
    defer workspace.deinit();
    try std.testing.expect(try workspace.fullMatch(("a" ** 8) ++ "x"));
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, state.positions[0..state.count]);
}

test "lookbehind width lower bounds retain valid and malformed UTF8 candidate boundaries" {
    for ([_][]const u8{ "(?<=\\C)x", "(?<=\\C\\C)x", "(?<=\\C{3})x", "(?<=)x", "(?<*(\\C))x", "(?<!\\C)x" }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, limits);
        defer value.deinit();
        try compareScans(value.program, &.{ "éx", "猫x", "😀x", "\x80x", "\xe0\x80\x80x", "é\x80x", "\x80éx", "é\xffx", "\xf0\x9f\x98x", "\xc3x" });
    }
}

test "lookbehind width preserves non-atomic partial evidence from impossible starts" {
    const input = "a" ** 50;
    for ([_]bool{ false, true }) |non_atomic| {
        const pattern = if (non_atomic) "\\C{50}(?<*\\A(?=.{100})a)b" else "\\C{50}(?<=\\A(?=.{100})a)b";
        var value = try regex.Regex.init(gpa, pattern, limits);
        defer value.deinit();
        try compareScans(value.program, &.{input});
        var workspace = try vm.Workspace.init(gpa, value.program, limits);
        defer workspace.deinit();
        try expectBehindWidths(&workspace, 1);
        try std.testing.expectEqual(if (non_atomic) regex.PartialResult.partial else .none, try workspace.partialMatch(input));
        try std.testing.expect(!workspace.tracking_partial);
    }
}

test "lookbehind width reads patched byte atoms and recomputes after serialization" {
    var options = limits;
    options.max_execution_steps = 512;
    for ([_][]const u8{
        "\\C{128}(?<=(?>(?=)(?:\\x{e080}|\\x{e081})))x",
        "\\C{128}(?<!(?>(?=)(?:\\x{e081})))x",
    }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, options);
        defer value.deinit();
        var before = try vm.Workspace.init(gpa, value.program, options);
        defer before.deinit();
        try expectBehindWidths(&before, 3);
        const instructions = @constCast(value.program.instructions);
        for (instructions) |*instruction| switch (instruction.*) {
            .literal_rune => |literal| if (literal.value == 0xe080 or literal.value == 0xe081) {
                instruction.* = .{ .literal_byte = .{ .value = @intCast(literal.value - 0xe000), .next = literal.next } };
            },
            else => {},
        };
        var actual = try vm.Workspace.init(gpa, value.program, options);
        defer actual.deinit();
        try expectBehindWidths(&actual, 1);
        try std.testing.expect(try actual.fullMatch(("\x80" ** 128) ++ "x"));
        const blob = try value.program.serialize(gpa);
        defer gpa.free(blob);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const loaded = try regex.Program.deserialize(arena.allocator(), blob);
        var roundtrip = try vm.Workspace.init(gpa, loaded, options);
        defer roundtrip.deinit();
        try expectBehindWidths(&roundtrip, 1);
        try std.testing.expect(try roundtrip.fullMatch(("\x80" ** 128) ++ "x"));
    }
}

test "lookbehind width finite windows avoid limit exhaustion and retain strict budgets" {
    const input = ("a" ** 512) ++ "x";
    var options = limits;
    options.max_execution_steps = 600;
    for ([_][]const u8{ "\\C{512}(?<=a)x", "\\C{512}(?<!b)x", "\\C{512}(?<*(a))x" }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, options);
        defer value.deinit();
        var actual = try vm.Workspace.init(gpa, value.program, options);
        defer actual.deinit();
        try std.testing.expect(try actual.fullMatch(input));
        const steps = actual.steps;
        var reference = try vm.Workspace.init(gpa, value.program, options);
        defer reference.deinit();
        @memset(reference.lookbehind_widths.?, width.unknown);
        try std.testing.expectError(error.RegexLimitExceeded, reference.fullMatch(input));
        var exact_options = options;
        exact_options.max_execution_steps = steps;
        var exact = try vm.Workspace.init(gpa, value.program, exact_options);
        defer exact.deinit();
        try std.testing.expect(try exact.fullMatch(input));
        exact_options.max_execution_steps -= 1;
        var short = try vm.Workspace.init(gpa, value.program, exact_options);
        defer short.deinit();
        try std.testing.expectError(error.RegexLimitExceeded, short.fullMatch(input));
        var trail_options = options;
        trail_options.max_capture_trail = 0;
        var trail = try vm.Workspace.init(gpa, value.program, trail_options);
        defer trail.deinit();
        try std.testing.expectError(error.RegexLimitExceeded, trail.fullMatch(input));
    }
}

test "lookbehind width graph analysis handles long chains cycles dispatch and overflow" {
    const count = 32768;
    const chain = try gpa.alloc(regex.model.Instruction, count);
    defer gpa.free(chain);
    for (chain[0 .. count - 1], 0..) |*instruction, index| instruction.* = .{ .literal_byte = .{ .value = 'a', .next = index + 1 } };
    chain[count - 1] = .sub_accept;
    const widths = try width.analyze(gpa, .{ .instructions = chain, .start = 0 });
    defer gpa.free(widths);
    try std.testing.expectEqual(@as(usize, count - 1), widths[0]);
    try std.testing.expectEqual(@as(usize, 0), widths[count - 1]);

    const instructions = [_]regex.model.Instruction{
        .sub_accept,
        .{ .literal_byte = .{ .value = 'a', .next = 0 } },
        .{ .split = .{ .left = 1, .right = 3 } },
        .{ .literal_byte = .{ .value = 'b', .next = 2 } },
        .{ .atomic = .{ .child = 1, .next = 1 } },
        .{ .dispatch = .{ .table = 0 } },
    };
    const dispatches = [_]regex.model.Dispatch{.{ .branches = &.{ 1, 4 } }};
    const graph = try width.analyze(gpa, .{ .instructions = &instructions, .start = 0, .dispatches = &dispatches });
    defer gpa.free(graph);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, width.unknown, width.unknown, 2, 2 }, graph);

    var doubling: [70]regex.model.Instruction = undefined;
    doubling[0] = .sub_accept;
    doubling[1] = .{ .literal_byte = .{ .value = 'a', .next = 0 } };
    for (doubling[2..], 2..) |*instruction, index| instruction.* = .{ .atomic = .{ .child = index - 1, .next = index - 1 } };
    const doubled = try width.analyze(gpa, .{ .instructions = &doubling, .start = 0 });
    defer gpa.free(doubled);
    try std.testing.expectEqual(width.unknown, doubled[doubled.len - 1]);
}

test "lookbehind width cache avoids ordinary allocations and reuses analysis" {
    var plain = try regex.Regex.init(gpa, "a(?=bc)bc", limits);
    defer plain.deinit();
    var ordinary = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 6 });
    {
        // Six allocations are the VM's existing slot/call/scratch storage.
        // A seventh cache allocation would fail this ordinary initialization.
        var workspace = try vm.Workspace.init(ordinary.allocator(), plain.program, limits);
        defer workspace.deinit();
        try std.testing.expect(workspace.lookbehind_widths == null);
        try std.testing.expect(!ordinary.has_induced_failure);
    }
    try std.testing.expectEqual(ordinary.allocated_bytes, ordinary.freed_bytes);
    var value = try regex.Regex.init(gpa, "\\C{8}(?<=a)x", limits);
    defer value.deinit();
    var counted = std.testing.FailingAllocator.init(gpa, .{});
    {
        var workspace = try vm.Workspace.init(counted.allocator(), value.program, limits);
        defer workspace.deinit();
        try std.testing.expect(try workspace.fullMatch(("a" ** 8) ++ "x"));
        const allocations = counted.allocations;
        const cache = workspace.lookbehind_widths.?.ptr;
        for (0..4) |_| try std.testing.expect(try workspace.fullMatch(("a" ** 8) ++ "x"));
        try std.testing.expectEqual(allocations, counted.allocations);
        try std.testing.expect(cache == workspace.lookbehind_widths.?.ptr);
    }
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "lookbehind width allocation failures clean graph scratch workspace and roundtrip" {
    const Harness = struct {
        fn run(allocator: std.mem.Allocator) !void {
            for ([_][]const u8{ "\\C{8}(?<=(a|aa))x", "\\C{8}(?<*(a|aa))x" }) |pattern| {
                var value = try regex.Regex.init(allocator, pattern, limits);
                defer value.deinit();
                var workspace = try vm.Workspace.init(allocator, value.program, limits);
                defer workspace.deinit();
                try std.testing.expect(try workspace.fullMatch(("a" ** 8) ++ "x"));
                const blob = try value.program.serialize(allocator);
                defer allocator.free(blob);
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const loaded = try regex.Program.deserialize(arena.allocator(), blob);
                var roundtrip = try vm.Workspace.init(allocator, loaded, limits);
                defer roundtrip.deinit();
                try std.testing.expect(try roundtrip.fullMatch(("a" ** 8) ++ "x"));
            }
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Harness.run, .{});
}
