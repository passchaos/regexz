const std = @import("std");
const regex = @import("../root.zig");
const gpa = std.testing.allocator;
const limits = regex.Limits{
    .max_execution_steps = 512,
    .max_backtrack_choices = 128,
    .max_capture_trail = 256,
    .linear_fallback = false,
};

const Case = struct {
    pattern: []const u8,
    input: []const u8,
    span: ?[2]usize,
    groups: []const ?[2]usize = &.{},
};

fn expectCase(program: regex.Program, case: Case, options: regex.Limits) !void {
    try std.testing.expect(program.extended);
    var workspace = try regex.ReplaceWorkspace.init(gpa, program, options);
    defer workspace.deinit();
    const found = try workspace.find(case.input, 0);
    if (case.span) |span| {
        const match = found orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(span[0], match.start);
        try std.testing.expectEqual(span[1], match.end);
        try std.testing.expectEqual(2 * (@as(usize, program.capture_count) + 1), match.slots.len);
        for (case.groups, 1..) |group, index| {
            if (group) |bounds| {
                try std.testing.expectEqual(bounds[0], match.slots[2 * index]);
                try std.testing.expectEqual(bounds[1], match.slots[2 * index + 1]);
                try std.testing.expectEqualStrings(case.input[bounds[0]..bounds[1]], match.group(case.input, index).?);
            } else try std.testing.expect(match.group(case.input, index) == null);
        }
        try std.testing.expect(match.group(case.input, @as(usize, program.capture_count) + 1) == null);
    } else try std.testing.expect(found == null);
}

fn checkCases(cases: []const Case) !void {
    for (cases) |case| {
        var value = try regex.Regex.init(gpa, case.pattern, limits);
        defer value.deinit();
        try expectCase(value.program, case, limits);
    }
}

// Spans and capture slots in these matrices were checked with PCRE2's
// pcre2_compile_8/pcre2_match_8 C API in UTF mode. `(?=)` forces the extended
// VM while leaving the consuming pattern and its capture priority intact.
test "extended nullable repeats preserve greedy lazy and mandatory capture priority" {
    try checkCases(&.{
        .{ .pattern = "(?=)(a?)*", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?)*?", .input = "a", .span = .{ 0, 0 }, .groups = &.{null} },
        .{ .pattern = "(?=)(a?)+", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?)+?", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)(a?){2,}", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?){2,}?", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?){3,}", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?){3,}?", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?)*", .input = "", .span = .{ 0, 0 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(a?)*?", .input = "", .span = .{ 0, 0 }, .groups = &.{null} },
        .{ .pattern = "(?=)(a?)+?", .input = "", .span = .{ 0, 0 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(a?){3,}?", .input = "", .span = .{ 0, 0 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(a?){0,2}", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?){0,2}?", .input = "a", .span = .{ 0, 0 }, .groups = &.{null} },
    });
}

test "extended nullable repeats retain body alternatives and nested reentry" {
    try checkCases(&.{
        .{ .pattern = "(?=)(a?)*b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)(a?)*?b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)((?:|a))*b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)((?:|a))*?b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)((a?)*)*b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{ .{ 2, 2 }, .{ 2, 2 } } },
        .{ .pattern = "(?=)((a?)*)*?b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{ .{ 0, 2 }, .{ 2, 2 } } },
        .{ .pattern = "(?=)((?:a?|b))*c", .input = "abbc", .span = .{ 0, 4 }, .groups = &.{.{ 3, 3 }} },
        .{ .pattern = "(?=)(a?|aa)*ab", .input = "aaab", .span = .{ 0, 4 }, .groups = &.{.{ 2, 2 }} },
        .{ .pattern = "(?=)(a?|aa)*?ab", .input = "aaab", .span = .{ 0, 4 }, .groups = &.{.{ 1, 2 }} },
        .{ .pattern = "(?=)((?:|a)*){2}b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)((?:|a)*){2,}b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{.{ 2, 2 }} },
        .{ .pattern = "(?=)(?:((?:|a))*){2}b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)((a?)*){2}b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{ .{ 1, 1 }, .{ 1, 1 } } },
        .{ .pattern = "(?=)((?:|a)+)b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)((?:|a){2,})b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)(?:a?)*z|a", .input = "a", .span = .{ 0, 1 } },
    });
}

test "extended nullable repeats handle references assertions atomic bodies and word wrappers" {
    try checkCases(&.{
        .{ .pattern = "(?=)(a?)(?:\\1)*b", .input = "b", .span = .{ 0, 1 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(a?)(?1)*b", .input = "b", .span = .{ 0, 1 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(a?)(?1)+b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{.{ 0, 1 }} },
        .{ .pattern = "(?=)(a?)(?(1)\\1|b)*c", .input = "c", .span = .{ 0, 1 }, .groups = &.{.{ 0, 0 }} },
        .{ .pattern = "(?=)(?:(?=a)|a)*b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:a?)*+b", .input = "ab", .span = .{ 0, 2 } },
        .{ .pattern = "(?=)(?:a?){2,}+b", .input = "ab", .span = .{ 0, 2 } },
        .{ .pattern = "(?=)(?:(?:猫$){0,2})+?", .input = "a", .span = .{ 0, 0 } },
        .{ .pattern = "(?=)(?:(?:猫$){0,2})+?", .input = "猫", .span = .{ 0, 3 } },
        .{ .pattern = "(?<!\\w)(?:(?:猫$){0,2})+?(?!\\w)", .input = "a", .span = null },
    });
}

test "extended nullable repeats restore capture reset longest and workspace state" {
    var value = try regex.Regex.init(gpa, "(?=)((a)?)*b", limits);
    defer value.deinit();
    const case = Case{ .pattern = "", .input = "ab", .span = .{ 0, 2 }, .groups = &.{ .{ 1, 1 }, .{ 0, 1 } } };
    try expectCase(value.program, case, limits);
    var reset_options = limits;
    reset_options.capture_reset = true;
    var reset = try regex.Regex.init(gpa, "(?=)((a)?)*b", reset_options);
    defer reset.deinit();
    var reset_case = case;
    reset_case.groups = &.{ .{ 1, 1 }, null };
    try expectCase(reset.program, reset_case, reset_options);

    var longest_options = limits;
    longest_options.longest = true;
    for ([_]bool{ false, true }) |lazy| {
        var longest = try regex.Regex.init(gpa, if (lazy) "(?=)(a?)*?" else "(?=)(a?)*", longest_options);
        defer longest.deinit();
        try expectCase(longest.program, .{ .pattern = "", .input = "a", .span = .{ 0, 1 }, .groups = if (lazy) &.{.{ 0, 1 }} else &.{.{ 1, 1 }} }, longest_options);
    }

    var reused = try regex.ReplaceWorkspace.init(gpa, value.program, limits);
    defer reused.deinit();
    const input = "aaab bb ab";
    for ([_]struct { from: usize, span: ?[2]usize }{
        .{ .from = 0, .span = .{ 0, 4 } },  .{ .from = 1, .span = .{ 1, 4 } },
        .{ .from = 4, .span = .{ 5, 6 } },  .{ .from = 6, .span = .{ 6, 7 } },
        .{ .from = 7, .span = .{ 8, 10 } }, .{ .from = 10, .span = null },
    }) |item| {
        const found = try reused.find(input, item.from);
        const actual: ?[2]usize = if (found) |match| .{ match.start, match.end } else null;
        try std.testing.expectEqual(item.span, actual);
    }
    try std.testing.expect(try reused.fullMatch("b"));
    try std.testing.expect(!try reused.fullMatch("a"));
    try std.testing.expectEqual(regex.PartialResult.partial, try reused.partialMatch("a"));
    try std.testing.expect(try reused.fullMatch("ab"));
}

test "extended nullable repeat guards keep execution choice trail and compile limits strict" {
    var value = try regex.Regex.init(gpa, "(?=)(a{0})+", limits);
    defer value.deinit();
    var no_choices = limits;
    no_choices.max_backtrack_choices = 0;
    var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, no_choices);
    defer workspace.deinit();
    try std.testing.expect(try workspace.fullMatch(""));
    const steps = workspace.backtrack_workspace.?.steps;
    const trail_count = workspace.backtrack_workspace.?.trail.items.len;
    try std.testing.expect(steps > 0 and steps < 32);
    try std.testing.expectEqual(@as(usize, 0), workspace.backtrack_workspace.?.choices.capacity);
    for ([_]bool{ false, true }) |at_limit| {
        var options = no_choices;
        options.max_execution_steps = if (at_limit) steps else steps - 1;
        var step_workspace = try regex.ReplaceWorkspace.init(gpa, value.program, options);
        defer step_workspace.deinit();
        if (at_limit) try std.testing.expect(try step_workspace.fullMatch("")) else try std.testing.expectError(error.RegexLimitExceeded, step_workspace.fullMatch(""));
        options = no_choices;
        options.max_capture_trail = if (at_limit) trail_count else trail_count - 1;
        var trail_workspace = try regex.ReplaceWorkspace.init(gpa, value.program, options);
        defer trail_workspace.deinit();
        if (at_limit) try std.testing.expect(try trail_workspace.fullMatch("")) else try std.testing.expectError(error.RegexLimitExceeded, trail_workspace.fullMatch(""));
    }
    var zero_min = try regex.Regex.init(gpa, "(?=)(a{0})*", no_choices);
    defer zero_min.deinit();
    var choice_workspace = try regex.ReplaceWorkspace.init(gpa, zero_min.program, no_choices);
    defer choice_workspace.deinit();
    try std.testing.expectError(error.RegexLimitExceeded, choice_workspace.fullMatch(""));

    var compile_limits = limits;
    compile_limits.max_instructions = value.program.instructions.len - 1;
    try std.testing.expectError(error.RegexLimitExceeded, regex.Regex.init(gpa, "(?=)(a{0})+", compile_limits));
    compile_limits.max_instructions += 1;
    var exact = try regex.Regex.init(gpa, "(?=)(a{0})+", compile_limits);
    defer exact.deinit();

    const empty: regex.model.Node = .empty;
    const repeat = regex.model.Node{ .repeat = .{ .child = &empty, .minimum = 0, .maximum = null } };
    const pair = regex.model.Node{ .pair = .{ .left = &repeat, .right = &repeat } };
    const root = regex.model.Node{ .pair = .{ .left = &pair, .right = &repeat } };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(error.RegexLimitExceeded, regex.compileParsed(arena.allocator(), .{
        .root = &root,
        .group_names = &.{},
        .group_nodes = &.{&root},
        .capture_count = 32766,
        .extended = true,
    }, limits));
}

test "extended nullable repeat guards leave linear and nonnullable repeats unchanged" {
    for ([_][]const u8{ "(a?)*", "(a?)+?", "(?:a?|b)*c" }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, .{});
        defer value.deinit();
        try std.testing.expect(!value.program.extended);
        try std.testing.expectEqual(@as(u16, 0), value.program.extra_slots);
        try std.testing.expect(try value.matches(gpa, if (std.mem.endsWith(u8, pattern, "c")) "abbc" else "a"));
    }
    for ([_][]const u8{ "(?=)(?:ab)+c", "(?=)(?:ab)+?c", "(?=)(?:ab){2,}c", "(?=)(?:ab){2,}?c" }) |pattern| {
        var value = try regex.Regex.init(gpa, pattern, limits);
        defer value.deinit();
        try std.testing.expectEqual(@as(u16, 0), value.program.extra_slots);
        try expectCase(value.program, .{ .pattern = pattern, .input = "ababc", .span = .{ 0, 5 } }, limits);
    }
    var auto_options = limits;
    auto_options.auto_callout = true;
    var auto = try regex.Regex.init(gpa, "(a?)*b", auto_options);
    defer auto.deinit();
    try expectCase(auto.program, .{ .pattern = "", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 1, 1 }} }, auto_options);
}

test "extended nullable repeat guards survive program serialization with captures" {
    for ([_]Case{
        .{ .pattern = "(?=)(a?)*b", .input = "ab", .span = .{ 0, 2 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?=)((a?)*)*?b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{ .{ 0, 2 }, .{ 2, 2 } } },
        .{ .pattern = "(?=)(a?){3,}?", .input = "a", .span = .{ 0, 1 }, .groups = &.{.{ 1, 1 }} },
        .{ .pattern = "(?<!\\w)(?:(?:猫$){0,2})+?(?!\\w)", .input = "a", .span = null },
    }) |case| {
        var value = try regex.Regex.init(gpa, case.pattern, limits);
        defer value.deinit();
        const blob = try value.program.serialize(gpa);
        defer gpa.free(blob);
        try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, blob[4..][0..2], .little));
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const loaded = try regex.Program.deserialize(arena.allocator(), blob);
        try std.testing.expectEqual(value.program.extra_slots, loaded.extra_slots);
        try expectCase(loaded, case, limits);
    }
}

test "extended nullable repeat serialization reads v4 splits and rejects malformed guards" {
    const legacy_instructions = [_]regex.model.Instruction{
        .accept, .{ .split = .{ .left = 0, .right = 0 } },
    };
    const legacy_program = regex.Program{ .instructions = &legacy_instructions, .start = 1, .body = 1, .extended = true };
    const current = try legacy_program.serialize(gpa);
    defer gpa.free(current);
    // The v4 split ends at `skip`; v5 appends a false progress-present byte.
    const legacy = try gpa.dupe(u8, current[0 .. current.len - 1]);
    defer gpa.free(legacy);
    std.mem.writeInt(u16, legacy[4..][0..2], 4, .little);
    var legacy_arena = std.heap.ArenaAllocator.init(gpa);
    defer legacy_arena.deinit();
    const loaded = try regex.Program.deserialize(legacy_arena.allocator(), legacy);
    try std.testing.expect(loaded.instructions[1].split.progress == null);
    var workspace = try regex.ReplaceWorkspace.init(gpa, loaded, limits);
    defer workspace.deinit();
    try std.testing.expect(try workspace.fullMatch(""));

    var instructions = [_]regex.model.Instruction{
        .accept,                                                                         .fail, .sub_accept,
        .{ .split = .{ .left = 0, .right = 1, .progress = .{ .slot = 2, .exit = 0 } } },
    };
    var program = regex.Program{ .instructions = &instructions, .start = 3, .body = 3, .extended = true, .extra_slots = 1 };
    for (0..6) |invalid| {
        instructions[3].split.progress = .{ .slot = 2, .exit = 0 };
        instructions[3].split.alternation = false;
        program.extended = true;
        switch (invalid) {
            0 => instructions[3].split.progress.?.slot = 0,
            1 => instructions[3].split.progress.?.slot = 3,
            2 => instructions[3].split.progress.?.exit = instructions.len,
            3 => instructions[3].split.progress.?.exit = 2,
            4 => instructions[3].split.alternation = true,
            5 => program.extended = false,
            else => unreachable,
        }
        const blob = try program.serialize(gpa);
        defer gpa.free(blob);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), blob));
    }
    instructions[3].split.progress = .{ .slot = 2, .exit = 0 };
    program.extended = true;
    const blob = try program.serialize(gpa);
    defer gpa.free(blob);
    for (1..8) |missing| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), blob[0 .. blob.len - missing]));
    }
    const malformed = try gpa.dupe(u8, blob);
    defer gpa.free(malformed);
    malformed[malformed.len - 7] = 2;
    var malformed_arena = std.heap.ArenaAllocator.init(gpa);
    defer malformed_arena.deinit();
    try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(malformed_arena.allocator(), malformed));
}

test "extended nullable repeat allocation failures roll back compile VM and serialization" {
    const Harness = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var options = limits;
            options.max_execution_steps = 4096;
            var value = try regex.Regex.init(allocator, "(?=)((?:a?|b)*)*c", options);
            defer value.deinit();
            var workspace = try regex.ReplaceWorkspace.init(allocator, value.program, options);
            defer workspace.deinit();
            try std.testing.expect(try workspace.fullMatch("abbc"));
            try std.testing.expect(!try workspace.fullMatch("abb"));
            try std.testing.expect(try workspace.fullMatch("c"));
            const blob = try value.program.serialize(allocator);
            defer allocator.free(blob);
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const loaded = try regex.Program.deserialize(arena.allocator(), blob);
            var roundtrip = try regex.ReplaceWorkspace.init(allocator, loaded, options);
            defer roundtrip.deinit();
            try std.testing.expect(try roundtrip.fullMatch("abbc"));
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Harness.run, .{});
}

test "extended nullable nested repeat folding preserves PCRE endpoint and capture priority" {
    try checkCases(&.{
        .{ .pattern = "(?=)(?:a+)*b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:a+?)*?b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:[ab]+)+c", .input = "abbc", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:[ab]+?)+?c", .input = "abbc", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:(?:a+?)*?)*?b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:(?:a+?)+?)*?b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:a+)*(a{1,2})$", .input = "aaaaa", .span = .{ 0, 5 }, .groups = &.{.{ 4, 5 }} },
        .{ .pattern = "(?=)(?:a+?)*?(a{1,2})$", .input = "aaaaa", .span = .{ 0, 5 }, .groups = &.{.{ 3, 5 }} },
        .{ .pattern = "(?=)((?:a+?)*?)b", .input = "aab", .span = .{ 0, 3 }, .groups = &.{.{ 0, 2 }} },
        .{ .pattern = "(?=)(?:(?>(?=)(?:a|b))+?)*?c", .input = "abbc", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:(?>(?=)(?:a|b))+)*c", .input = "abbc", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:(?:猫|é)+?)*?x", .input = "猫éx", .span = .{ 0, 6 } },
        .{ .pattern = "(?=)(?:(?>(?=)(?:\\x{e080}|\\x{e081}))+?)*?x", .input = "\u{e080}\u{e081}x", .span = .{ 0, 7 } },
        .{ .pattern = "(?=)(?:\\C+?)*?b", .input = "aab", .span = .{ 0, 3 } },
        // Each boundary below would be wrong under an unrestricted collapse.
        .{ .pattern = "(?=)(?:a{2,}?)*?(?=aa?$)", .input = "aaaaa", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:a+)*?(?=aa?$)", .input = "aaaaa", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:a+?)*(?=aa?$)", .input = "aaaaa", .span = .{ 0, 4 } },
        .{ .pattern = "(?=)(?:a++)*?(?=aa?$)", .input = "aaaaa", .span = .{ 3, 3 } },
        .{ .pattern = "(?=)(?:(?>a+))*?(?=aa?$)", .input = "aaaaa", .span = .{ 3, 3 } },
        .{ .pattern = "(?=)(a+?)*?(?:aaa|aa)$", .input = "aaaaa", .span = .{ 0, 5 }, .groups = &.{.{ 1, 2 }} },
        .{ .pattern = "(?=)(?:(a)+?)*?(?:aaa|aa)$", .input = "aaaaa", .span = .{ 0, 5 }, .groups = &.{.{ 1, 2 }} },
        .{ .pattern = "(?=)(?:(?:(?=a)a)+?)*?b", .input = "aab", .span = .{ 0, 3 } },
        .{ .pattern = "(?=)(?:(?:ab)+?)*?x", .input = "ababx", .span = .{ 0, 5 } },
    });
}

test "extended nullable nested repeat folding retains callout side effects" {
    const State = struct {
        positions: [8]usize = undefined,
        count: usize = 0,
        fn call(context: ?*anyopaque, spec: regex.CalloutSpec, position: usize) regex.CalloutAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(spec.number == 1 and self.count < self.positions.len);
            self.positions[self.count] = position;
            self.count += 1;
            return .proceed;
        }
    };
    var state = State{};
    var options = limits;
    options.callout = .{ .context = &state, .function = State.call };
    var value = try regex.Regex.init(gpa, "(?=)(?:(?:a(?C1))+)*(?:c|ab)", options);
    defer value.deinit();
    try expectCase(value.program, .{ .pattern = "", .input = "aab", .span = .{ 0, 3 } }, options);
    // PCRE invokes the second-position callout twice while retrying a
    // different partition. Folding this side-effecting atom gives [1, 2].
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 2 }, state.positions[0..state.count]);

    const Counter = struct {
        fn call(context: ?*anyopaque, _: regex.CalloutSpec, _: usize) regex.CalloutAction {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
            return .proceed;
        }
    };
    var count: usize = 0;
    options = limits;
    options.auto_callout = true;
    options.callout = .{ .context = &count, .function = Counter.call };
    var auto = try regex.Regex.init(gpa, "\\A(?:a+)*x", options);
    defer auto.deinit();
    var auto_workspace = try regex.ReplaceWorkspace.init(gpa, auto.program, options);
    defer auto_workspace.deinit();
    try std.testing.expectError(error.RegexLimitExceeded, auto_workspace.fullMatch("a" ** 16));
    try std.testing.expect(count > 16);
    options.auto_callout = false;
    count = 0;
    var pure = try regex.Regex.init(gpa, "\\A(?:a+)*x", options);
    defer pure.deinit();
    var pure_workspace = try regex.ReplaceWorkspace.init(gpa, pure.program, options);
    defer pure_workspace.deinit();
    try std.testing.expect(!try pure_workspace.fullMatch("a" ** 16));
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "extended nullable nested atomic scalar repeats complete within strict budgets" {
    var atom: std.ArrayList(u8) = .empty;
    defer atom.deinit(gpa);
    try atom.appendSlice(gpa, "(?>(?=)(?:");
    for (0..64) |index| {
        if (index != 0) try atom.append(gpa, '|');
        var buffer: [20]u8 = undefined;
        try atom.appendSlice(gpa, try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{@as(u21, 0xe080) + @as(u21, @intCast(index))}));
    }
    try atom.appendSlice(gpa, "))");
    const input = ("\u{e0bf}" ** 32) ++ "x";
    var options = limits;
    options.max_execution_steps = 8192;
    for ([_]bool{ false, true }) |lazy| {
        const pattern = try std.mem.concat(gpa, u8, &.{ "\\A((?:", atom.items, if (lazy) "+?)*?)x\\z" else "+)*)x\\z" });
        defer gpa.free(pattern);
        var value = try regex.Regex.init(gpa, pattern, options);
        defer value.deinit();
        try expectCase(value.program, .{ .pattern = "", .input = input, .span = .{ 0, input.len }, .groups = &.{.{ 0, input.len - 1 }} }, options);
        var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, options);
        defer workspace.deinit();
        try std.testing.expect(try workspace.fullMatch(input));
        try std.testing.expect(!try workspace.fullMatch(input[0 .. input.len - 1]));
        try std.testing.expect((try workspace.find(input[0 .. input.len - 1], 0)) == null);
        const blob = try value.program.serialize(gpa);
        defer gpa.free(blob);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const loaded = try regex.Program.deserialize(arena.allocator(), blob);
        try expectCase(loaded, .{ .pattern = "", .input = input, .span = .{ 0, input.len }, .groups = &.{.{ 0, input.len - 1 }} }, options);
    }
}

fn expectStickyFind(workspace: *regex.ReplaceWorkspace, input: []const u8, from: usize, span: ?[2]usize) !void {
    const steps = workspace.steps;
    const choice_capacity = workspace.choices.capacity;
    const found = try workspace.find(input, from);
    const actual: ?[2]usize = if (found) |match| .{ match.start, match.end } else null;
    try std.testing.expectEqual(span, actual);
    try std.testing.expect(workspace.pike_active);
    // These are interpreter counters/storage. A warm Pike search must not
    // reset or re-enter the bounded VM, even after restoring default limits.
    try std.testing.expectEqual(steps, workspace.steps);
    try std.testing.expectEqual(choice_capacity, workspace.choices.capacity);
}

test "extended nullable legal Pike fallback stays active across input offset and EOF changes" {
    var value = try regex.Regex.init(gpa, "(?:(?:[xyz]+)*)*", .{});
    defer value.deinit();
    for ([_]usize{ 0, 1, 2 }) |budget| {
        var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = budget });
        defer workspace.deinit();
        workspace.fast_kind = .none;
        workspace.search_dfa_ineligible = true;
        try std.testing.expect(!workspace.pike_active);
        const first = (try workspace.find("A", 0)).?;
        try std.testing.expectEqual(@as(usize, 0), first.start);
        try std.testing.expectEqual(@as(usize, 0), first.end);
        try std.testing.expect(workspace.pike_active and workspace.steps > budget);
        workspace.limits.max_execution_steps = (regex.Limits{}).max_execution_steps;
        const input = "A" ** 64;
        for (0..input.len + 1) |from| try expectStickyFind(&workspace, input, from, .{ from, from });
        try expectStickyFind(&workspace, "xyz", 0, .{ 0, 3 });
        try expectStickyFind(&workspace, "xyz", 3, .{ 3, 3 });
        try expectStickyFind(&workspace, "xA", 1, .{ 1, 1 });
        try expectStickyFind(&workspace, "", 0, .{ 0, 0 });
        try expectStickyFind(&workspace, "", 1, null);
        try expectStickyFind(&workspace, "ABC", 4, null);
    }
}

test "extended nullable sticky Pike preserves same-start captures and unsuccessful searches" {
    var value = try regex.Regex.init(gpa, "(a|ab)c", .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = 0 });
    defer workspace.deinit();
    workspace.fast_kind = .none;
    workspace.search_dfa_ineligible = true;
    const first = (try workspace.find("abc", 0)).?;
    try std.testing.expectEqualStrings("ab", first.group("abc", 1).?);
    try std.testing.expect(workspace.pike_active);
    workspace.limits.max_execution_steps = (regex.Limits{}).max_execution_steps;
    try expectStickyFind(&workspace, "zzabc", 2, .{ 2, 5 });
    try std.testing.expectEqualSlices(usize, &.{ 2, 4 }, workspace.slots[2..4]);
    try expectStickyFind(&workspace, "abc", 1, null);
    try expectStickyFind(&workspace, "c", 0, null);
    try expectStickyFind(&workspace, "abc", 0, .{ 0, 3 });
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, workspace.slots[2..4]);
    workspace.steps = 0;
    const replaced = try workspace.replaceAll("abc abc", "[$1]");
    defer gpa.free(replaced);
    try std.testing.expectEqualStrings("[ab] [ab]", replaced);
    try std.testing.expectEqual(@as(usize, 0), workspace.steps);
}

test "extended nullable sticky Pike retains notempty and notempty-atstart filtering" {
    for ([_]bool{ false, true }) |at_start| {
        const pattern = if (at_start) "(*NOTEMPTY_ATSTART)(?:(?:[xyz]+)*)*" else "(*NOTEMPTY)(?:(?:[xyz]+)*)*";
        var value = try regex.Regex.init(gpa, pattern, .{});
        defer value.deinit();
        var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = 0 });
        defer workspace.deinit();
        workspace.fast_kind = .none;
        workspace.search_dfa_ineligible = true;
        const first = try workspace.find("AB", 0);
        if (at_start) {
            try std.testing.expectEqual(@as(usize, 1), first.?.start);
            try std.testing.expectEqual(@as(usize, 1), first.?.end);
        } else try std.testing.expect(first == null);
        try std.testing.expect(workspace.pike_active);
        workspace.limits.max_execution_steps = (regex.Limits{}).max_execution_steps;
        try expectStickyFind(&workspace, "AB", 1, if (at_start) .{ 2, 2 } else null);
        try expectStickyFind(&workspace, "AB", 2, null);
        try expectStickyFind(&workspace, "xA", 0, .{ 0, 1 });
        try expectStickyFind(&workspace, "", 0, null);
    }
}

test "extended nullable sticky Pike honors disabled fallback longest and extended limits" {
    var value = try regex.Regex.init(gpa, "(?:(?:[xyz]+)*)*", .{});
    defer value.deinit();
    for ([_]bool{ false, true }) |longest| {
        var strict = try regex.ReplaceWorkspace.init(gpa, value.program, .{
            .max_execution_steps = 0,
            .linear_fallback = longest,
            .longest = longest,
        });
        defer strict.deinit();
        strict.fast_kind = .none;
        strict.search_dfa_ineligible = true;
        try std.testing.expectError(error.RegexLimitExceeded, strict.find("A", 0));
        try std.testing.expect(!strict.pike_active and strict.pike_workspace == null);
    }
    var active = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = 0 });
    defer active.deinit();
    active.fast_kind = .none;
    active.search_dfa_ineligible = true;
    try std.testing.expect((try active.find("A", 0)) != null);
    active.limits.linear_fallback = false;
    try std.testing.expectError(error.RegexLimitExceeded, active.find("A", 0));
    active.limits.linear_fallback = true;
    active.limits.longest = true;
    try std.testing.expectError(error.RegexLimitExceeded, active.find("A", 0));
    active.limits.longest = false;
    try expectStickyFind(&active, "A", 0, .{ 0, 0 });

    var extended = try regex.Regex.init(gpa, "(?=)(?:a?)*b", .{});
    defer extended.deinit();
    var extended_workspace = try regex.ReplaceWorkspace.init(gpa, extended.program, .{ .max_execution_steps = 0 });
    defer extended_workspace.deinit();
    try std.testing.expectError(error.RegexLimitExceeded, extended_workspace.find("ab", 0));
    try std.testing.expect(!extended_workspace.pike_active and extended_workspace.pike_workspace == null);
}

test "extended nullable sticky Pike preserves deterministic fast paths" {
    var value = try regex.Regex.init(gpa, "a+", .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = 0 });
    defer workspace.deinit();
    try std.testing.expect(workspace.fast_kind == .set_run);
    const found = (try workspace.find("aaa", 0)).?;
    try std.testing.expectEqual(@as(usize, 3), found.end);
    try std.testing.expect((try workspace.find("bb", 0)) == null);
    try std.testing.expect(!workspace.pike_active and workspace.pike_workspace == null);
    try std.testing.expectEqual(@as(usize, 0), workspace.steps);
}

test "extended nullable sticky Pike activation follows successful allocation and cleans failures" {
    var value = try regex.Regex.init(gpa, "(a|ab)c", .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{ .max_execution_steps = 0 });
    defer workspace.deinit();
    workspace.fast_kind = .none;
    workspace.search_dfa_ineligible = true;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    workspace.allocator = failing.allocator();
    defer workspace.allocator = gpa;
    try std.testing.expectError(error.OutOfMemory, workspace.find("abc", 0));
    try std.testing.expect(!workspace.pike_active and workspace.pike_workspace == null);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    workspace.allocator = gpa;
    try std.testing.expect((try workspace.find("abc", 0)) != null);
    try std.testing.expect(workspace.pike_active);

    const Harness = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var expression = try regex.Regex.init(allocator, "(a|ab)c", .{});
            defer expression.deinit();
            var repeated = try regex.ReplaceWorkspace.init(allocator, expression.program, .{ .max_execution_steps = 0 });
            defer repeated.deinit();
            repeated.fast_kind = .none;
            repeated.search_dfa_ineligible = true;
            const first = (try repeated.find("abc", 0)).?;
            try std.testing.expectEqualStrings("ab", first.group("abc", 1).?);
            try std.testing.expect(repeated.pike_active);
            repeated.limits.max_execution_steps = (regex.Limits{}).max_execution_steps;
            const steps = repeated.steps;
            try std.testing.expect((try repeated.find("zzabc", 2)) != null);
            try std.testing.expect((try repeated.find("c", 0)) == null);
            try std.testing.expectEqual(steps, repeated.steps);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Harness.run, .{});
}
