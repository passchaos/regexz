const std = @import("std");
const regex = @import("../root.zig");
const model = @import("model.zig");
const byte_compile = @import("byte_compile.zig");
const pike = @import("pike.zig");

test "native byte lowering keeps original instruction indices and scalar ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ranges = [_]model.Range{
        .{ .first = 0x7f, .last = 0x81 },
        .{ .first = 0x7ff, .last = 0x801 },
        .{ .first = 0xd7ff, .last = 0xe001 },
        .{ .first = 0xffff, .last = 0x10001 },
        .{ .first = 0x10fffe, .last = 0x10ffff },
    };
    const instructions = [_]model.Instruction{
        .accept,
        .{ .save = .{ .slot = 1, .next = 0 } },
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 1 } },
        .{ .save = .{ .slot = 0, .next = 2 } },
    };
    const original = regex.Program{ .instructions = &instructions, .start = 3, .body = 2, .accept = 0 };
    const program = try byte_compile.lower(arena.allocator(), original, .{});
    try std.testing.expect(program.linear_bytes);
    try std.testing.expectEqual(original.start, program.start);
    try std.testing.expectEqual(original.body, program.body);
    try std.testing.expectEqual(original.accept, program.accept);
    try std.testing.expectEqual(@as(usize, 1), program.instructions[1].save.slot);
    for (program.instructions) |instruction| switch (instruction) {
        .consume => |consume| try std.testing.expect(consume.byte_mode),
        .literal_rune, .star => return error.TestUnexpectedResult,
        else => {},
    };
    var workspace = try pike.Workspace.init(std.testing.allocator, program);
    defer workspace.deinit();
    for ([_]u21{ 0x7e, 0x7f, 0x80, 0x81, 0x82, 0x7fe, 0x7ff, 0x800, 0x801, 0x802, 0xd7fe, 0xd7ff, 0xe000, 0xe001, 0xe002, 0xfffe, 0xffff, 0x10000, 0x10001, 0x10002, 0x10fffd, 0x10fffe, 0x10ffff }) |rune| {
        var bytes: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(rune, &bytes);
        var expected = false;
        for (ranges) |range| expected = expected or (rune >= range.first and rune <= range.last);
        try std.testing.expectEqual(expected, try workspace.fullMatch(program, bytes[0..len]));
        if (expected and len > 1) {
            try std.testing.expectEqual(regex.PartialResult.partial, try workspace.partialMatch(program, bytes[0 .. len - 1]));
        }
    }
    for ([_][]const u8{ &.{0x80}, &.{ 0xc0, 0x80 }, &.{ 0xe0, 0x80, 0x80 }, &.{ 0xed, 0xa0, 0x80 }, &.{ 0xf0, 0x80, 0x80, 0x80 }, &.{ 0xf4, 0x90, 0x80, 0x80 } }) |invalid| {
        try std.testing.expect(!try workspace.fullMatch(program, invalid));
    }
}

test "native byte lowering expands Unicode stars as whole greedy atoms" {
    var value = try regex.Regex.init(std.testing.allocator, "é*X", .{});
    defer value.deinit();
    var had_star = false;
    for (value.program.instructions) |instruction| had_star = had_star or instruction == .star;
    try std.testing.expect(had_star);
    const program = try byte_compile.lower(value.arena.allocator(), value.program, .{});
    var workspace = try pike.Workspace.init(std.testing.allocator, program);
    defer workspace.deinit();
    try std.testing.expect(try workspace.fullMatch(program, "ééX"));
    try std.testing.expect(!try workspace.fullMatch(program, &.{ 0xc3, 'X' }));
    try std.testing.expect(!try workspace.fullMatch(program, &.{ 0xa9, 'X' }));
    const input = "\xff\x80ééX";
    const match = (try workspace.find(program, input, 0)).?;
    try std.testing.expectEqual(@as(usize, 2), match.start);
    try std.testing.expectEqual(input.len, match.end);
}

test "native byte lowering preserves raw byte consumers and enforces expanded limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
    const instructions = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0, .byte_mode = true } },
    };
    const original = regex.Program{ .instructions = &instructions, .start = 1, .body = 1 };
    const program = try byte_compile.lower(arena.allocator(), original, .{});
    try std.testing.expectEqual(instructions.len, program.instructions.len);
    try std.testing.expect(program.instructions[1].consume.byte_mode);
    var workspace = try pike.Workspace.init(std.testing.allocator, program);
    defer workspace.deinit();
    try std.testing.expect(try workspace.fullMatch(program, &.{0xff}));
    try std.testing.expect(try workspace.fullMatch(program, &.{0x80}));
    const unicode_instructions = [_]model.Instruction{
        .accept,
        .{ .literal_rune = .{ .value = 0x1f600, .next = 0 } },
    };
    const unicode_program = regex.Program{ .instructions = &unicode_instructions, .start = 1, .body = 1 };
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lower(arena.allocator(), unicode_program, .{ .max_instructions = 3 }));
    try std.testing.expect(unicode_instructions[1] == .literal_rune);
}

test "native byte lowering releases every allocation after failures" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const ranges = [_]model.Range{.{ .first = 0x80, .last = 0x10ffff }};
            const instructions = [_]model.Instruction{
                .accept,
                .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0 } },
            };
            const program = try byte_compile.lower(gpa, .{ .instructions = &instructions, .start = 1, .body = 1 }, .{});
            defer gpa.free(program.instructions);
            for (program.instructions) |instruction| {
                if (instruction == .consume) gpa.free(instruction.consume.set.ranges);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}

const rust_word = "[\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]";

test "native byte lowering compiles nested raw and Unicode captures under default limit" {
    // Semantic source for (?-u:(\xFF)(?u:(\w)))(\w). Rust scopes are
    // normalized by the caller; the byte sidecar owns the raw atom.
    const source = "(.)(" ++ rust_word ++ ")(" ++ rust_word ++ ")";
    const spans = [_]regex.AtomSpan{.{ .start = 1, .end = 2, .atom = .{ .byte_set = .{ 0, 0, 0, @as(u64, 1) << 63 } } }};
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source, .atoms = &spans }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{ .max_execution_steps = 0, .linear_fallback = false });
    defer workspace.deinit();
    const input = "\xffé猫";
    const match = (try workspace.find(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 0), match.start);
    try std.testing.expectEqual(input.len, match.end);
    try std.testing.expectEqualStrings("\xff", match.group(input, 1).?);
    try std.testing.expectEqualStrings("é", match.group(input, 2).?);
    try std.testing.expectEqualStrings("猫", match.group(input, 3).?);
    const recovered = "\x80\xffé猫";
    try std.testing.expectEqual(@as(usize, 1), (try workspace.find(recovered, 0)).?.start);
    try std.testing.expect((try workspace.find("\xff\x80猫", 0)) == null);
    try std.testing.expect(workspace.backtrack_workspace == null);
}

test "native byte lowering compiles folded raw complement followed by Unicode classes" {
    // Semantic source for (?i:(?i-u:[^a-z]))\p{L}(?u-i:\w).
    const source = ".\\p{L}" ++ rust_word;
    var mask = [4]u64{ ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0) };
    for ('a'..'z' + 1) |byte| mask[byte >> 6] &= ~(@as(u64, 1) << @intCast(byte & 63));
    for ('A'..'Z' + 1) |byte| mask[byte >> 6] &= ~(@as(u64, 1) << @intCast(byte & 63));
    const spans = [_]regex.AtomSpan{.{ .start = 0, .end = 1, .atom = .{ .byte_set = mask } }};
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source, .atoms = &spans }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{ .max_execution_steps = 0, .linear_fallback = false });
    defer workspace.deinit();
    const input = "fooé猫α";
    const match = (try workspace.find(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 4), match.start);
    try std.testing.expectEqual(input.len, match.end);
    try std.testing.expect(try workspace.fullMatch("\xffé猫"));
    try std.testing.expect(!try workspace.fullMatch("Aé猫"));
    try std.testing.expect(!try workspace.fullMatch("\xff\x80猫"));
}

test "native byte lowering enforces exact expanded limit after Unicode suffix sharing" {
    const source = "(" ++ rust_word ++ ")(" ++ rust_word ++ ")";
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{});
    defer value.deinit();
    const count = value.program.instructions.len;
    try std.testing.expect(count < (regex.Limits{}).max_instructions);
    try std.testing.expectError(error.RegexLimitExceeded, regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{ .max_instructions = count - 1 }));
    var exact = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{ .max_instructions = count });
    defer exact.deinit();
    try std.testing.expectEqual(count, exact.program.instructions.len);
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, exact.program, .{});
    defer workspace.deinit();
    const input = "é猫";
    const match = (try workspace.find(input, 0)).?;
    try std.testing.expectEqualStrings("é", match.group(input, 1).?);
    try std.testing.expectEqualStrings("猫", match.group(input, 2).?);
}

test "native byte lowering Unicode suffix sharing releases allocation failures" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var input_arena = std.heap.ArenaAllocator.init(gpa);
            defer input_arena.deinit();
            const parsed = try regex.parseBridged(input_arena.allocator(), .{ .source = rust_word }, .{});
            const instructions = [_]model.Instruction{
                .accept,
                .{ .consume = .{ .set = parsed.root.set, .next = 0 } },
            };
            // Give the canonicalizer the failure allocator directly, so
            // every registry growth and output allocation is exercised.
            const program = try byte_compile.lower(gpa, .{ .instructions = &instructions, .start = 1, .body = 1 }, .{});
            defer {
                for (program.instructions) |instruction| {
                    if (instruction == .consume) gpa.free(instruction.consume.set.ranges);
                }
                gpa.free(program.instructions);
            }
            var workspace = try pike.Workspace.init(gpa, program);
            defer workspace.deinit();
            try std.testing.expect(try workspace.fullMatch(program, "猫"));
            try std.testing.expect(!try workspace.fullMatch(program, "\xff"));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}

fn chargedBytes(program: regex.Program) usize {
    var bytes = program.instructions.len * @sizeOf(model.Instruction);
    for (program.instructions) |instruction| {
        if (instruction == .consume) bytes += instruction.consume.set.ranges.len * @sizeOf(model.Range);
    }
    if (program.ucp_word) |word| bytes += word.ranges.len * @sizeOf(model.Range);
    return bytes;
}

const native_opt_in = regex.Limits{
    .max_instructions = 1 << 20,
    .max_native_program_bytes = 100 * 1024 * 1024,
};

test "native byte lowering opt in program budget accepts nine Unicode repetitions and captures" {
    const source = "(?:((?:\\p{L}){1,3})){1,3}";
    try std.testing.expectError(error.RegexLimitExceeded, regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{}));
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, native_opt_in);
    defer value.deinit();
    try std.testing.expect(value.program.instructions.len > (regex.Limits{}).max_instructions);
    try std.testing.expect(chargedBytes(value.program) <= native_opt_in.max_native_program_bytes.?);
    var limits = native_opt_in;
    limits.max_execution_steps = 0;
    limits.linear_fallback = false;
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, limits);
    defer workspace.deinit();
    const first = (try workspace.find("abcdefghi9", 0)).?;
    try std.testing.expectEqual(@as(usize, 9), first.end);
    try std.testing.expectEqualStrings("ghi", first.group("abcdefghi9", 1).?);
    const input = "\xff é猫αΩ9";
    const second = (try workspace.find(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 2), second.start);
    try std.testing.expectEqualStrings("Ω", second.group(input, 1).?);
    try std.testing.expect(workspace.backtrack_workspace == null);
    // The new cap applies to the explicit byte compiler. Legacy compilation
    // keeps its existing instruction and execution limits.
    var legacy = try regex.Regex.init(std.testing.allocator, source, .{ .max_native_program_bytes = 0 });
    defer legacy.deinit();
    try std.testing.expect(try legacy.matches(std.testing.allocator, "abcdefghi"));
}

test "native byte lowering program byte cap charges final instructions and consumer ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
    const instructions = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0 } },
    };
    const original = regex.Program{ .instructions = &instructions, .start = 1, .body = 1 };
    const baseline = try byte_compile.lower(arena.allocator(), original, .{});
    const bytes = chargedBytes(baseline);
    try std.testing.expectEqual(3 * @sizeOf(model.Instruction) + 2 * @sizeOf(model.Range), bytes);
    var stats = byte_compile.Stats{};
    const exact = try byte_compile.lowerWithStats(arena.allocator(), original, .{ .max_native_program_bytes = bytes }, &stats);
    try std.testing.expectEqual(bytes, chargedBytes(exact));
    try std.testing.expectEqual(bytes, stats.projected_program_bytes);
    try std.testing.expectEqual(exact.instructions.len, stats.emitted_instructions);
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf(model.Range)), stats.charged_range_bytes);
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lowerWithStats(arena.allocator(), original, .{ .max_native_program_bytes = bytes - 1 }, &stats));
    try std.testing.expectEqual(@as(usize, 0), stats.emitted_instructions);
    try std.testing.expect(stats.projected_program_bytes > bytes - 1);
}

test "native byte lowering program byte cap conservatively charges shared raw ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
    const set = model.Set{ .ranges = &ranges };
    const instructions = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = set, .next = 0, .byte_mode = true } },
        .{ .consume = .{ .set = set, .next = 1, .byte_mode = true } },
    };
    const original = regex.Program{ .instructions = &instructions, .start = 2, .body = 2 };
    const bytes = 3 * @sizeOf(model.Instruction) + 2 * @sizeOf(model.Range);
    var stats = byte_compile.Stats{};
    const program = try byte_compile.lowerWithStats(arena.allocator(), original, .{ .max_native_program_bytes = bytes }, &stats);
    try std.testing.expectEqual(bytes, chargedBytes(program));
    try std.testing.expectEqual(@as(usize, 0), stats.automata_built);
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lower(arena.allocator(), original, .{ .max_native_program_bytes = bytes - @sizeOf(model.Range) }));
}

test "native byte lowering repeat class cache builds once and preflights before a large graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try regex.parseBridged(arena.allocator(), .{ .source = "\\p{L}" }, .{});
    const one = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = parsed.root.set, .next = 0 } },
    };
    // A nested arena's physical capacity depends on whether its backing
    // allocator can resize chunks in place. Reset the same fixed backing
    // buffer before each compile so capacity equality compares the same
    // allocation/resize environment, independently of earlier output IR
    // and the separately allocated duplicate input range slices.
    const backing = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(backing);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    var one_stats = byte_compile.Stats{};
    _ = try byte_compile.lowerWithStats(fixed.allocator(), .{ .instructions = &one, .start = 1, .body = 1 }, native_opt_in, &one_stats);
    var repeated: [10]model.Instruction = undefined;
    repeated[0] = .accept;
    for (repeated[1..], 1..) |*instruction, index| {
        var set = parsed.root.set;
        if (index & 1 == 0) set.ranges = try arena.allocator().dupe(model.Range, set.ranges);
        instruction.* = .{ .consume = .{ .set = set, .next = index - 1 } };
    }
    fixed.reset();
    var stats = byte_compile.Stats{};
    const program = try byte_compile.lowerWithStats(fixed.allocator(), .{ .instructions = &repeated, .start = 9, .body = 9 }, native_opt_in, &stats);
    try std.testing.expectEqual(@as(usize, 9), stats.unicode_atoms);
    try std.testing.expectEqual(@as(usize, 1), stats.automata_built);
    try std.testing.expectEqual(@as(usize, 8), stats.automata_cache_hits);
    try std.testing.expectEqual(one_stats.trie_nodes, stats.trie_nodes);
    try std.testing.expectEqual(one_stats.canonical_nodes, stats.canonical_nodes);
    try std.testing.expectEqual(one_stats.scratch_capacity_bytes, stats.scratch_capacity_bytes);
    try std.testing.expectEqual(chargedBytes(program), stats.projected_program_bytes);
    var large: [601]model.Instruction = undefined;
    large[0] = .accept;
    for (large[1..], 1..) |*instruction, index| {
        instruction.* = .{ .consume = .{ .set = parsed.root.set, .next = index - 1 } };
    }
    fixed.reset();
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lowerWithStats(fixed.allocator(), .{ .instructions = &large, .start = 600, .body = 600 }, .{ .max_instructions = 1 << 20, .max_native_program_bytes = 1024 * 1024 }, &stats));
    try std.testing.expectEqual(@as(usize, 1), stats.automata_built);
    try std.testing.expect(stats.unicode_atoms < 600);
    try std.testing.expectEqual(@as(usize, 0), stats.emitted_instructions);
    try std.testing.expect(stats.projected_program_bytes > 1024 * 1024);
    try std.testing.expectEqual(one_stats.scratch_capacity_bytes, stats.scratch_capacity_bytes);
}

test "native byte lowering impossible byte cap rejects before allocator or UTF8 construction" {
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0x10ffff }};
    const instructions = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0 } },
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var stats = byte_compile.Stats{};
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lowerWithStats(failing.allocator(), .{ .instructions = &instructions, .start = 1, .body = 1 }, .{ .max_native_program_bytes = 0 }, &stats));
    try std.testing.expectEqual(@as(usize, 0), stats.automata_built);
    try std.testing.expectEqual(@as(usize, 0), stats.emitted_instructions);
    try std.testing.expect(!failing.has_induced_failure);
    // A synthetic range count must fail its checked multiplication before
    // traversing the borrowed slice or allocating a byte graph.
    const pointer: [*]const model.Range = &ranges;
    const overflow = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = .{ .ranges = pointer[0..std.math.maxInt(usize)] }, .next = 0, .byte_mode = true } },
    };
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lowerWithStats(failing.allocator(), .{ .instructions = &overflow, .start = 1, .body = 1 }, native_opt_in, &stats));
    try std.testing.expect(!failing.has_induced_failure);
}

test "native byte lowering cached byte budget allocations and failures preserve cleanup" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
            const instructions = [_]model.Instruction{
                .accept,
                .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0 } },
                .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 1 } },
                .{ .literal_rune = .{ .value = '中', .next = 2 } },
            };
            var stats = byte_compile.Stats{};
            const program = try byte_compile.lowerWithStats(gpa, .{ .instructions = &instructions, .start = 3, .body = 3 }, .{ .max_native_program_bytes = 4096 }, &stats);
            defer {
                for (program.instructions) |instruction| {
                    if (instruction == .consume) gpa.free(instruction.consume.set.ranges);
                }
                gpa.free(program.instructions);
            }
            try std.testing.expectEqual(@as(usize, 2), stats.automata_built);
            try std.testing.expectEqual(@as(usize, 1), stats.automata_cache_hits);
            var workspace = try pike.Workspace.init(gpa, program);
            defer workspace.deinit();
            try std.testing.expect(try workspace.fullMatch(program, "中éé"));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}

test "native byte lowering budget failure releases cached automata before graph emission" {
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
    const instructions = [_]model.Instruction{
        .accept,
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 0 } },
        .{ .consume = .{ .set = .{ .ranges = &ranges }, .next = 1 } },
        .{ .literal_rune = .{ .value = '中', .next = 2 } },
    };
    const original = regex.Program{ .instructions = &instructions, .start = 3, .body = 3 };
    const baseline = try byte_compile.lower(std.testing.allocator, original, .{});
    defer {
        for (baseline.instructions) |instruction| {
            if (instruction == .consume) std.testing.allocator.free(instruction.consume.set.ranges);
        }
        std.testing.allocator.free(baseline.instructions);
    }
    var stats = byte_compile.Stats{};
    try std.testing.expectError(error.RegexLimitExceeded, byte_compile.lowerWithStats(std.testing.allocator, original, .{ .max_native_program_bytes = chargedBytes(baseline) - 1 }, &stats));
    try std.testing.expectEqual(@as(usize, 2), stats.automata_built);
    try std.testing.expectEqual(@as(usize, 1), stats.automata_cache_hits);
    try std.testing.expectEqual(@as(usize, 0), stats.emitted_instructions);
    try std.testing.expectEqual(@as(usize, 0), stats.charged_range_bytes);
}
