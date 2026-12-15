const std = @import("std");
const regex = @import("../root.zig");
const bridge = @import("source_bridge.zig");
const m = regex.model;
const gpa = std.testing.allocator;

fn mask(bytes: []const u8) [4]u64 {
    var result = [_]u64{0} ** 4;
    for (bytes) |byte| result[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
    return result;
}

fn expectInvalid(source: []const u8, atoms: []const bridge.AtomSpan) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidRegex, regex.parseBridged(arena.allocator(), .{ .source = source, .atoms = atoms }, .{}));
}

test "bridge spans reject malformed ordering boundaries and hidden atoms" {
    const atom = m.NativeAtom{ .byte_set = mask("a") };
    try expectInvalid("..", &.{.{ .start = 1, .end = 1, .atom = atom }});
    try expectInvalid("..", &.{.{ .start = 0, .end = 3, .atom = atom }});
    try expectInvalid("..", &.{ .{ .start = 1, .end = 2, .atom = atom }, .{ .start = 0, .end = 1, .atom = atom } });
    try expectInvalid("...", &.{ .{ .start = 0, .end = 2, .atom = atom }, .{ .start = 1, .end = 3, .atom = atom } });
    try expectInvalid("é", &.{.{ .start = 1, .end = 2, .atom = atom }});
    try expectInvalid("é", &.{.{ .start = 0, .end = 1, .atom = atom }});
    try expectInvalid("\xff", &.{});
    try expectInvalid("[.]", &.{.{ .start = 1, .end = 2, .atom = atom }});
    try expectInvalid("\\x61", &.{.{ .start = 2, .end = 3, .atom = atom }});
    try expectInvalid("(?x)# hidden\n.", &.{.{ .start = 7, .end = 8, .atom = atom }});
    try expectInvalid("a*", &.{.{ .start = 1, .end = 2, .atom = atom }});
    // A UTF-8 scalar can be an entire placeholder; no marker value is special.
    var re = try regex.Regex.initBridged(gpa, .{ .source = "é", .atoms = &.{.{ .start = 0, .end = 2, .atom = atom }} }, .{});
    defer re.deinit();
    try std.testing.expect(try re.matches(gpa, "a"));
    try std.testing.expect(!try re.matches(gpa, "é"));
}

test "bridge typed atoms retain scopes priority and capture numbering" {
    const source = "(?<raw>.)é(?<tail>[ab]+)";
    const offset = std.mem.indexOfScalar(u8, source, '.').?;
    var re = try regex.Regex.initBridged(gpa, .{
        .source = source,
        .atoms = &.{.{ .start = offset, .end = offset + 1, .atom = .{ .byte_set = mask("\xffA") } }},
    }, .{ .max_execution_steps = 1, .max_backtrack_choices = 1 });
    defer re.deinit();
    try std.testing.expect(re.program.linear_bytes);
    try std.testing.expect(!re.program.extended and !re.program.dfa_eligible);
    try std.testing.expectEqual(@as(u16, 2), re.program.capture_count);
    try std.testing.expectEqual(@as(?u16, 1), re.groupIndex("raw"));
    try std.testing.expectEqual(@as(?u16, 2), re.groupIndex("tail"));
    var captures = try regex.Captures.init(gpa, re.program);
    defer captures.deinit(gpa);
    const input = "x\xfféabba!";
    const found = (try re.find(gpa, input, &captures)).?;
    try std.testing.expectEqual(@as(usize, 1), found.start);
    try std.testing.expectEqual(@as(usize, 8), found.end);
    try std.testing.expectEqualStrings("\xff", captures.group(input, 1).?);
    try std.testing.expectEqualStrings("abba", captures.group(input, 2).?);
    try std.testing.expect(try re.matches(gpa, "\xfféabba"));
    try std.testing.expect(!try re.matches(gpa, "\xff\xc3abba"));
    try std.testing.expectEqual(regex.PartialResult.partial, try re.partialMatch(gpa, "\xff\xc3"));
    try std.testing.expectEqual(regex.PartialResult.full, try re.partialMatch(gpa, "\xfféa"));
    try std.testing.expect(re.program.literal == null and re.program.fast_branch == null and re.program.required_literals == null);
}

test "bridge natural private use text and names never become native tags" {
    var re = try regex.Regex.initBridged(gpa, .{ .source = "(?<marker>\u{f0000})" }, .{});
    defer re.deinit();
    try std.testing.expect(try re.matches(gpa, "\u{f0000}"));
    try std.testing.expect(!try re.matches(gpa, "a"));
    try std.testing.expectEqual(@as(?u16, 1), re.groupIndex("marker"));
    for (re.program.instructions) |instruction| {
        try std.testing.expect(instruction != .native_assertion);
        if (instruction == .consume) try std.testing.expect(instruction.consume.byte_mode);
        try std.testing.expect(instruction != .literal_rune and instruction != .star);
    }
}

test "bridge initialization owns source names and atom values" {
    var source = "(?<owned>.)".*;
    var atoms = [_]bridge.AtomSpan{.{ .start = 9, .end = 10, .atom = .{ .byte_set = mask("a") } }};
    var re = try regex.Regex.initBridged(gpa, .{ .source = &source, .atoms = &atoms }, .{});
    defer re.deinit();
    @memset(&source, 'x');
    atoms[0].atom = .{ .byte_set = mask("b") };
    try std.testing.expectEqual(@as(?u16, 1), re.groupIndex("owned"));
    try std.testing.expect(try re.matches(gpa, "a"));
    try std.testing.expect(!try re.matches(gpa, "b"));
}

test "bridge line rules operate on semantic class unions before expansion" {
    const patterns = [_][]const u8{ "[\\na]", "(?:\\n|a)", "(?:\\n|(?:a|b))", "(?<x>(?:\\n|a))", "[\\s\\S]+" };
    for (patterns) |source| {
        var re = try regex.Regex.initBridged(gpa, .{ .source = source, .config = .{ .line_ban = .{ .first = '\n' } } }, .{});
        defer re.deinit();
        try std.testing.expect(try re.matches(gpa, "a"));
        try std.testing.expect(!try re.matches(gpa, "\n"));
    }
    for ([_][]const u8{ "\\n", "a\\nb", "(?:\\n|ab)", "(?<n>\\n)|a", "\\n?", "[\\r\\n]" }) |source| {
        try std.testing.expectError(error.LineTerminatorInPattern, regex.Regex.initBridged(gpa, .{
            .source = source,
            .config = .{ .line_ban = .{ .first = '\r', .second = '\n' } },
        }, .{}));
    }
    var empty = try regex.Regex.initBridged(gpa, .{
        .source = ".",
        .atoms = &.{.{ .start = 0, .end = 1, .atom = .{ .byte_set = mask("") } }},
        .config = .{ .line_ban = .{ .first = '\n' } },
    }, .{});
    defer empty.deinit();
    try std.testing.expect(!try empty.matches(gpa, "a"));
    try std.testing.expectError(error.InvalidRegex, regex.Regex.initBridged(gpa, .{ .source = "a", .config = .{ .line_ban = .{ .first = 0xff } } }, .{}));
}

test "bridge bans singleton consumers while retaining wider classes and assertions" {
    for ([_][]const u8{ "\\x00", "a\\x00", "\\x00?", "[\\x00]", "(?<x>\\x00)|a" }) |source| {
        try std.testing.expectError(error.BannedByteInPattern, regex.Regex.initBridged(gpa, .{ .source = source, .config = .{ .banned_byte = 0 } }, .{}));
    }
    for ([_][]const u8{ "[\\x00a]", "(?:\\x00|a)", "[^\\x00]" }) |source| {
        var re = try regex.Regex.initBridged(gpa, .{ .source = source, .config = .{ .banned_byte = 0 } }, .{});
        defer re.deinit();
        try std.testing.expect(try re.matches(gpa, "a"));
    }
    var re = try regex.Regex.initBridged(gpa, .{
        .source = "..",
        .atoms = &.{
            .{ .start = 0, .end = 1, .atom = .{ .assertion = .{ .kind = .start_line, .terminator = 0 } } },
            .{ .start = 1, .end = 2, .atom = .{ .byte_set = mask("a\n\x00") } },
        },
        .config = .{ .banned_byte = 0, .line_ban = .{ .first = '\n' } },
    }, .{});
    defer re.deinit();
    try std.testing.expect(try re.matches(gpa, "a"));
    try std.testing.expect(try re.matches(gpa, "\x00"));
    try std.testing.expect(!try re.matches(gpa, "\n"));
}

test "bridge parsing preserves typed capture nodes and source offsets" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const source = "(?<x>.{2})(?<y>(?:\\n|a))";
    const offset = std.mem.indexOfScalar(u8, source, '.').?;
    const parsed = try regex.parseBridged(arena.allocator(), .{
        .source = source,
        .atoms = &.{.{ .start = offset, .end = offset + 1, .atom = .{ .byte_set = mask("a\xff") } }},
        .config = .{ .line_ban = .{ .first = '\n' } },
    }, .{});
    try std.testing.expect(parsed.linear_bytes);
    try std.testing.expectEqual(@as(u16, 2), parsed.capture_count);
    try std.testing.expect(parsed.group_nodes[0] == parsed.root);
    try std.testing.expectEqual(@as(u16, 1), parsed.group_nodes[1].capture.index);
    try std.testing.expectEqual(@as(u16, 2), parsed.group_nodes[2].capture.index);
    try std.testing.expect(parsed.group_nodes[1].capture.child.repeat.child.* == .native);
    try std.testing.expect(!parsed.group_nodes[2].capture.child.set.matches('\n'));
    try std.testing.expectError(error.UnsupportedRegexFeature, regex.Regex.initBridged(gpa, .{ .source = "a(?=b)" }, .{}));
    try std.testing.expectError(error.InvalidRegex, regex.Regex.initBridged(gpa, .{ .source = "\\Q.\\E", .atoms = &.{.{ .start = 2, .end = 3, .atom = .{ .byte_set = mask("a") } }} }, .{}));
}

test "bridge class union leaves source AST and capture tables intact" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var raw = [_]m.Range{ .{ .first = 'b', .last = 'b' }, .{ .first = '\n', .last = '\n' }, .{ .first = 'a', .last = 'a' } };
    const saved = raw;
    const set = try @import("classes.zig").normalize(allocator, &raw, false, .none, 3);
    try std.testing.expectEqualDeep(saved, raw);
    const left = m.Node{ .set = set };
    const right_mask = mask("c");
    const right = m.Node{ .set = .{ .ranges = &.{.{ .first = 'c', .last = 'c' }}, .ascii = .{ right_mask[0], right_mask[1] }, .ascii_only = true } };
    const alternative = m.Node{ .alternate = .{ .left = &left, .right = &right } };
    const capture = m.Node{ .capture = .{ .index = 1, .name = "stable", .child = &alternative } };
    const original_nodes = [_]*const m.Node{ &capture, &capture };
    const prepared = try bridge.prepare(allocator, .{
        .root = &capture,
        .group_names = &.{.{ .name = "stable", .index = 1 }},
        .group_nodes = &original_nodes,
        .capture_count = 1,
        .extended = false,
        .linear_bytes = true,
    }, .{ .line_ban = .{ .first = '\n' } }, .{});
    try std.testing.expectEqualDeep(saved, raw);
    try std.testing.expect(left.set.matches('\n'));
    try std.testing.expect(capture.capture.child == &alternative);
    try std.testing.expect(original_nodes[0] == &capture and original_nodes[1] == &capture);
    try std.testing.expect(prepared.group_nodes.ptr != original_nodes[0..].ptr);
    try std.testing.expect(prepared.group_nodes[0] == prepared.root and prepared.group_nodes[1] == prepared.root);
    const final_set = prepared.root.capture.child.set;
    try std.testing.expect(!final_set.matches('\n'));
    try std.testing.expect(final_set.matches('a') and final_set.matches('b') and final_set.matches('c'));
}

test "bridge byte iteration and caller workspace preserve empty-match boundaries" {
    var re = try regex.Regex.initBridged(gpa, .{ .source = "" }, .{});
    defer re.deinit();
    var workspace = try regex.Workspace.init(gpa, re.program);
    defer workspace.deinit();
    try std.testing.expect(re.matchesWithWorkspace(&workspace, ""));
    try std.testing.expect(!re.matchesWithWorkspace(&workspace, "é"));
    var matches = try re.findAll(gpa, "é");
    defer matches.deinit();
    for ([_]usize{ 0, 1, 2 }) |offset| {
        const found = (try matches.next()).?;
        try std.testing.expectEqual(offset, found.start);
        try std.testing.expectEqual(offset, found.end);
    }
    try std.testing.expect(try matches.next() == null);
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    const source = "(?<x>.)é(?:\\n|[ab])+";
    const offset = std.mem.indexOfScalar(u8, source, '.').?;
    var re = try regex.Regex.initBridged(allocator, .{
        .source = source,
        .atoms = &.{.{ .start = offset, .end = offset + 1, .atom = .{ .byte_set = mask("\xffa") } }},
        .config = .{ .line_ban = .{ .first = '\n' }, .banned_byte = 0 },
    }, .{});
    defer re.deinit();
    const bytes = try re.program.serialize(allocator);
    defer allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const restored = try regex.Program.deserialize(arena.allocator(), bytes);
    var workspace = try regex.ReplaceWorkspace.init(allocator, restored, .{});
    defer workspace.deinit();
    const found = (try workspace.find("z\xfféab", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), found.start);
    try std.testing.expectEqual(@as(usize, 6), found.end);
}

test "bridge compile deserialize and workspace release every failed allocation" {
    try std.testing.checkAllAllocationFailures(gpa, allocationScenario, .{});
}

test "bridge version six records raw consumers and parameterized assertions" {
    const set = m.Set{ .ranges = &.{.{ .first = 0xff, .last = 0xff }}, .ascii_only = false };
    const program = regex.Program{
        .instructions = &.{ .accept, .{ .consume = .{ .set = set, .next = 0, .byte_mode = true } }, .{ .native_assertion = .{ .value = .{ .kind = .end_line, .terminator = 0xfe }, .next = 1 } } },
        .start = 2,
        .body = 2,
        .accept = 0,
        .linear_bytes = true,
    };
    const bytes = try program.serialize(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, bytes[4..6], .little));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const restored = try regex.Program.deserialize(arena.allocator(), bytes);
    try std.testing.expect(restored.linear_bytes);
    try std.testing.expect(restored.instructions[1].consume.byte_mode);
    try std.testing.expect(restored.instructions[1].consume.set.matches(0xff));
    try std.testing.expectEqual(m.native_types.Kind.end_line, restored.instructions[2].native_assertion.value.kind);
    try std.testing.expectEqual(@as(u8, 0xfe), restored.instructions[2].native_assertion.value.terminator);

    // No optional metadata is present: the first opcode begins at byte 69,
    // then accept (1), one-range consume (18), and native assertion (7).
    try std.testing.expectEqual(@as(usize, 95), bytes.len);
    const corrupt = try gpa.dupe(u8, bytes);
    defer gpa.free(corrupt);
    for ([_]struct { offset: usize, value: u8 }{
        .{ .offset = 69, .value = 0xff }, // unknown opcode
        .{ .offset = 87, .value = 2 }, // invalid byte-mode boolean
        .{ .offset = 87, .value = 0 }, // rune consumer in byte mode
        .{ .offset = 89, .value = 0xff }, // unknown assertion kind
        .{ .offset = 7, .value = 0 }, // native instructions in legacy mode
        .{ .offset = 7, .value = 0x90 }, // unknown flags
        .{ .offset = 4, .value = 5 }, // native opcode in legacy format
    }) |mutation| {
        @memcpy(corrupt, bytes);
        corrupt[mutation.offset] = mutation.value;
        try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), corrupt));
    }
    for (0..bytes.len) |len| try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), bytes[0..len]));
    @memcpy(corrupt, bytes);
    corrupt[6] |= 4;
    corrupt[44] = 0; // incorrect non-ASCII first set
    corrupt[45] = 0;
    const repaired = try regex.Program.deserialize(arena.allocator(), corrupt);
    try std.testing.expect(repaired.first.nonascii and !repaired.first.empty and repaired.skip_start);
    var invalid = program;
    invalid.linear_bytes = false;
    try std.testing.expectError(error.InvalidRegex, invalid.serialize(gpa));
    invalid = program;
    invalid.extended = true;
    try std.testing.expectError(error.InvalidRegex, invalid.serialize(gpa));
    invalid = program;
    invalid.dfa_eligible = true;
    try std.testing.expectError(error.InvalidRegex, invalid.serialize(gpa));
    invalid = program;
    invalid.literal = "wrong shortcut";
    try std.testing.expectError(error.InvalidRegex, invalid.serialize(gpa));

    var legacy = try regex.Regex.init(gpa, "[ab]+", .{});
    defer legacy.deinit();
    const old = try legacy.program.serialize(gpa);
    defer gpa.free(old);
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, old[4..6], .little));
    const old_restored = try regex.Program.deserialize(arena.allocator(), old);
    try std.testing.expect(!old_restored.linear_bytes);
    for (old_restored.instructions) |instruction| if (instruction == .consume) try std.testing.expect(!instruction.consume.byte_mode);
    const legacy_empty = regex.Program{ .instructions = &.{.accept}, .start = 0 };
    const v4 = try legacy_empty.serialize(gpa);
    defer gpa.free(v4);
    std.mem.writeInt(u16, v4[4..6], 4, .little);
    const v4_restored = try regex.Program.deserialize(arena.allocator(), v4);
    try std.testing.expect(!v4_restored.linear_bytes);
    try std.testing.expect(v4_restored.instructions[0] == .accept);
}

test "bridge native serialization rejects reachable compiler placeholders" {
    const instructions = [_]m.Instruction{
        .accept,
        .sub_accept,
        .ret,
        .{ .save = .{ .slot = 1, .next = 0 } },
        .{ .literal_byte = .{ .value = 'a', .next = 3 } },
        .{ .save = .{ .slot = 0, .next = 4 } },
        .{ .split = .{ .left = 4, .right = 4 } },
        .{ .dispatch = .{ .table = 0 } },
    };
    const branches = [_]usize{ 4, 4 };
    const program = regex.Program{
        .instructions = &instructions,
        .start = 5,
        .body = 4,
        .accept = 0,
        .linear_bytes = true,
        .dispatches = &.{.{ .branches = &branches }},
    };
    const bytes = try program.serialize(gpa);
    defer gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const restored = try regex.Program.deserialize(arena.allocator(), bytes);
    try std.testing.expect(restored.instructions[1] == .sub_accept and restored.instructions[2] == .ret);
    var workspace = try regex.ReplaceWorkspace.init(gpa, restored, .{});
    defer workspace.deinit();
    const found = (try workspace.find("za", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), found.start);
    try std.testing.expectEqual(@as(usize, 2), found.end);

    // One two-branch dispatch adds 272 bytes to the 69-byte header. The
    // literal's continuation is at 353 and the split's right edge at 369.
    try std.testing.expectEqual(@as(usize, 397), bytes.len);
    const corrupt = try gpa.dupe(u8, bytes);
    defer gpa.free(corrupt);
    for ([_]u32{ 1, 2 }) |placeholder| {
        for ([_]usize{ 12, 16, 20, 353 }) |offset| {
            @memcpy(corrupt, bytes);
            std.mem.writeInt(u32, corrupt[offset..][0..4], placeholder, .little);
            try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), corrupt));
        }
        @memcpy(corrupt, bytes);
        std.mem.writeInt(u32, corrupt[353..357], 6, .little);
        std.mem.writeInt(u32, corrupt[369..373], placeholder, .little);
        try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), corrupt));
        @memcpy(corrupt, bytes);
        std.mem.writeInt(u32, corrupt[353..357], 7, .little);
        std.mem.writeInt(u32, corrupt[73..77], placeholder, .little);
        try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), corrupt));

        var structured = instructions;
        structured[4].literal_byte.next = placeholder;
        var invalid = program;
        invalid.instructions = &structured;
        try std.testing.expectError(error.InvalidRegex, invalid.serialize(gpa));
    }
    // Cycles are bounded by the graph walk's visited set, while unreachable
    // placeholders and inactive dispatch tables remain legal.
    var cycle = instructions;
    cycle[4].literal_byte.next = 6;
    var cyclic = program;
    cyclic.instructions = &cycle;
    const cycle_bytes = try cyclic.serialize(gpa);
    defer gpa.free(cycle_bytes);
    const cycle_restored = try regex.Program.deserialize(arena.allocator(), cycle_bytes);
    try std.testing.expect(cycle_restored.linear_bytes);
}

test "bridge native serialization admits only supported legacy assertions" {
    const instructions = [_]m.Instruction{
        .accept,
        .{ .assertion = .{ .kind = .start_text, .next = 0 } },
        .sub_accept,
        .ret,
    };
    const program = regex.Program{ .instructions = &instructions, .start = 1, .body = 1, .accept = 0, .linear_bytes = true };
    const bytes = try program.serialize(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqual(@as(usize, 78), bytes.len);
    const corrupt = try gpa.dupe(u8, bytes);
    defer gpa.free(corrupt);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (std.meta.tags(m.Assertion)) |kind| {
        const supported = switch (kind) {
            .start_text,
            .end_text,
            .start_line,
            .end_line,
            .word_boundary,
            .no_word_boundary,
            .end_text_or_newline,
            .not_after_cr,
            => true,
            else => false,
        };
        var variants = instructions;
        variants[1].assertion.kind = kind;
        var candidate = program;
        candidate.instructions = &variants;
        @memcpy(corrupt, bytes);
        corrupt[71] = @intFromEnum(kind);
        if (supported) {
            const accepted = try candidate.serialize(gpa);
            defer gpa.free(accepted);
            const restored = try regex.Program.deserialize(arena.allocator(), corrupt);
            try std.testing.expectEqual(kind, restored.instructions[1].assertion.kind);
        } else {
            try std.testing.expectError(error.InvalidRegex, candidate.serialize(gpa));
            try std.testing.expectError(error.InvalidRegex, regex.Program.deserialize(arena.allocator(), corrupt));
        }
        // The extended legacy VM continues to accept the same enum values in
        // both supported old wire formats.
        candidate.linear_bytes = false;
        candidate.extended = true;
        const legacy = try candidate.serialize(gpa);
        defer gpa.free(legacy);
        const old = try regex.Program.deserialize(arena.allocator(), legacy);
        try std.testing.expect(!old.linear_bytes and old.extended);
        try std.testing.expectEqual(kind, old.instructions[1].assertion.kind);
        std.mem.writeInt(u16, legacy[4..6], 4, .little);
        const v4 = try regex.Program.deserialize(arena.allocator(), legacy);
        try std.testing.expect(!v4.linear_bytes and v4.extended);
        try std.testing.expectEqual(kind, v4.instructions[1].assertion.kind);
    }
}

test "bridge native compilation rejects POSIX longest instead of changing priority" {
    try std.testing.expectError(error.UnsupportedRegexFeature, regex.Regex.initBridged(gpa, .{ .source = "a|aa" }, .{ .longest = true }));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(error.UnsupportedRegexFeature, regex.parseBridged(arena.allocator(), .{ .source = "a|aa" }, .{ .longest = true }));
    const parsed = try regex.parseBridged(arena.allocator(), .{ .source = "a|aa" }, .{});
    try std.testing.expectError(error.UnsupportedRegexFeature, regex.compileParsed(arena.allocator(), parsed, .{ .longest = true }));
    var native = try regex.Regex.initBridged(gpa, .{ .source = "a|aa" }, .{});
    defer native.deinit();
    var native_captures = try regex.Captures.init(gpa, native.program);
    defer native_captures.deinit(gpa);
    const first = (try native.find(gpa, "aa", &native_captures)).?;
    try std.testing.expectEqual(@as(usize, 1), first.end);
    var legacy = try regex.Regex.init(gpa, "a|aa", .{ .longest = true });
    defer legacy.deinit();
    var legacy_captures = try regex.Captures.init(gpa, legacy.program);
    defer legacy_captures.deinit(gpa);
    const longest = (try legacy.find(gpa, "aa", &legacy_captures)).?;
    try std.testing.expectEqual(@as(usize, 2), longest.end);
}
