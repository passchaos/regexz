const std = @import("std");
const regex = @import("../root.zig");
const pike = @import("pike.zig");

test "native Pike captures match ordinary Unicode ordered execution at every start" {
    const patterns = [_][]const u8{
        "(a|aa)*b",           "(a|ab)(b?)",   "(ab|a)(b*)", "(?:(a)|(b))+", "(a*)(a*)",
        "(a*?)(a*)",          "((a?)*)b?",
        "(é|éé)*(x?)",
        "(é*?)(é*)",
        "(猫|猫狗)(狗?)",
        "(\\p{L}+)(\\p{N}+)", "(a+)(a+)(a*)", "((a)|b)+",   "(a)(b)?",
    };
    const inputs = [_][]const u8{ "", "a", "b", "ab", "aab", "aaab", "abc", "aaa", "abab", "é", "ééx", "x猫狗狗y", "café12", "a1b2", "\xffééx", "\x80猫1", "\xc3é2" };
    for (patterns) |pattern| {
        var old = try regex.Regex.init(std.testing.allocator, pattern, .{});
        defer old.deinit();
        var native = try regex.Regex.initBridged(std.testing.allocator, .{ .source = pattern }, .{});
        defer native.deinit();
        var expected = try regex.ReplaceWorkspace.init(std.testing.allocator, old.program, .{});
        defer expected.deinit();
        var actual = try regex.ReplaceWorkspace.init(std.testing.allocator, native.program, .{ .max_execution_steps = 0, .linear_fallback = false });
        defer actual.deinit();
        for (inputs) |input| {
            for (0..input.len + 1) |from| {
                const left = try expected.find(input, from);
                const right = try actual.find(input, from);
                try std.testing.expectEqual(left == null, right == null);
                if (left) |match| {
                    try std.testing.expectEqual(match.start, right.?.start);
                    try std.testing.expectEqual(match.end, right.?.end);
                    try std.testing.expectEqualSlices(usize, match.slots, right.?.slots);
                }
            }
            try std.testing.expectEqual(try old.matches(std.testing.allocator, input), try actual.fullMatch(input));
            try std.testing.expectEqual(try old.partialMatch(std.testing.allocator, input), try actual.partialMatch(input));
        }
        try std.testing.expect(actual.pike_workspace != null);
        try std.testing.expect(actual.backtrack_workspace == null);
        try std.testing.expect(actual.search_dfa_workspace == null);
    }
}

test "native Pike advances raw bytes inside UTF8 and recovers Unicode after invalid bytes" {
    const all = [4]u64{ ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0) };
    const raw_spans = [_]regex.AtomSpan{
        .{ .start = 1, .end = 2, .atom = .{ .byte_set = all } },
        .{ .start = 4, .end = 5, .atom = .{ .byte_set = all } },
    };
    var raw = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(.)(.)", .atoms = &raw_spans }, .{});
    defer raw.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, raw.program, .{ .max_execution_steps = 0, .linear_fallback = false });
    defer workspace.deinit();
    const input = "你";
    for (0..2) |from| {
        const match = (try workspace.find(input, from)).?;
        try std.testing.expectEqual(from, match.start);
        try std.testing.expectEqual(from + 2, match.end);
        try std.testing.expectEqualStrings(input[from .. from + 1], match.group(input, 1).?);
        try std.testing.expectEqualStrings(input[from + 1 .. from + 2], match.group(input, 2).?);
    }
    try std.testing.expect((try workspace.find(input, 2)) == null);
    const span = [_]regex.AtomSpan{.{ .start = 1, .end = 2, .atom = .{ .byte_set = all } }};
    var mixed = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(.+)(é)", .atoms = &span }, .{});
    defer mixed.deinit();
    var mixed_workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, mixed.program, .{});
    defer mixed_workspace.deinit();
    const bytes = "\xff\x80éé";
    const match = (try mixed_workspace.find(bytes, 0)).?;
    try std.testing.expectEqualStrings("\xff\x80é", match.group(bytes, 1).?);
    try std.testing.expectEqualStrings("é", match.group(bytes, 2).?);
    try std.testing.expect(try mixed_workspace.fullMatch(bytes));
    try std.testing.expectEqual(regex.PartialResult.partial, try mixed_workspace.partialMatch("\xff\xc3"));
}

test "native Pike typed assertions use original bytes including nonzero from and EOF" {
    const spans = [_]regex.AtomSpan{
        .{ .start = 0, .end = 2, .atom = .{ .assertion = .{ .kind = .word_boundary_unicode } } },
        .{ .start = 6, .end = 8, .atom = .{ .assertion = .{ .kind = .word_boundary_unicode } } },
    };
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "\\b(é)\\b", .atoms = &spans }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
    defer workspace.deinit();
    const input = "\xffé! é";
    const first = (try workspace.find(input, 1)).?;
    try std.testing.expectEqual(@as(usize, 1), first.start);
    try std.testing.expectEqual(@as(usize, 3), first.end);
    const last = (try workspace.find(input, 3)).?;
    try std.testing.expectEqual(@as(usize, 5), last.start);
    try std.testing.expectEqual(input.len, last.end);
    try std.testing.expect((try workspace.find(input, input.len)) == null);
    try std.testing.expect(try workspace.fullMatch("é"));
}

test "native Pike full and partial retain lower priority alternatives and truncated scalars" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(é|éx)" }, .{});
    defer value.deinit();
    var workspace = try regex.Workspace.init(std.testing.allocator, value.program);
    defer workspace.deinit();
    for ([_]struct { input: []const u8, result: regex.PartialResult }{
        .{ .input = "", .result = .partial },  .{ .input = "\xc3", .result = .partial },
        .{ .input = "é", .result = .full },
        .{ .input = "éx", .result = .full },
        .{ .input = "éy", .result = .none },
        .{ .input = "\xff", .result = .none },
    }) |case| {
        try std.testing.expectEqual(case.result, workspace.partialMatch(value.program, case.input));
        try std.testing.expectEqual(case.result == .full, value.matchesWithWorkspace(&workspace, case.input));
    }
}

test "native Pike accepts capture counts above legacy fallback eligibility" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "()" ** 128 ++ "(a+)" }, .{});
    defer value.deinit();
    try std.testing.expect(pike.eligible(value.program));
    var legacy = value.program;
    legacy.linear_bytes = false;
    try std.testing.expect(!pike.eligible(legacy));
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{ .max_execution_steps = 0, .linear_fallback = false });
    defer workspace.deinit();
    const match = (try workspace.find("aaa", 0)).?;
    try std.testing.expectEqualStrings("", match.group("aaa", 128).?);
    try std.testing.expectEqualStrings("aaa", match.group("aaa", 129).?);
}

test "native Pike work grows linearly for ambiguous captured programs" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "((a|aa)*)(b?)c" }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{ .max_execution_steps = 1, .linear_fallback = false });
    defer workspace.deinit();
    var previous: usize = 0;
    for ([_]usize{ 1024, 2048, 4096 }) |length| {
        const input = try std.testing.allocator.alloc(u8, length);
        defer std.testing.allocator.free(input);
        @memset(input, 'a');
        try std.testing.expect((try workspace.find(input, 0)) == null);
        const stats = workspace.pike_workspace.?.stats;
        const work = stats.closure_steps + stats.thread_steps;
        try std.testing.expect(stats.closure_steps <= (length + 1) * value.program.instructions.len);
        try std.testing.expect(stats.thread_steps <= (length + 1) * value.program.instructions.len);
        if (previous != 0) {
            try std.testing.expect(work <= previous * 2 + value.program.instructions.len * 2);
            try std.testing.expect(work + value.program.instructions.len * 2 >= previous * 2);
        }
        previous = work;
    }
}

test "native Pike sparse starts avoid copying captures for every input byte" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "()" ** 64 ++ "(aé+|ab+)" }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
    defer workspace.deinit();
    var input: [65536]u8 = undefined;
    @memset(&input, 'x');
    @memcpy(input[input.len - 5 ..], "aéé");
    const match = (try workspace.find(&input, 0)).?;
    try std.testing.expectEqual(input.len - 5, match.start);
    const stats = workspace.pike_workspace.?.stats;
    try std.testing.expectEqual(@as(usize, 1), stats.start_threads);
    try std.testing.expect(stats.capture_words < value.program.instructions.len * match.slots.len * 8);
}

test "native Pike workspace reuses allocations and cleans up allocation failures" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var value = try regex.Regex.initBridged(gpa, .{ .source = "(a|é)*x" }, .{});
            defer value.deinit();
            var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{});
            defer workspace.deinit();
            try std.testing.expect((try workspace.find("aéx", 0)) != null);
            try std.testing.expect(try workspace.fullMatch("aéx"));
            try std.testing.expectEqual(regex.PartialResult.partial, try workspace.partialMatch("a\xc3"));
            var caller = try regex.Workspace.init(gpa, value.program);
            defer caller.deinit();
            try std.testing.expect(value.matchesWithWorkspace(&caller, "aéx"));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(a|é)*x" }, .{});
    defer value.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var workspace = try regex.ReplaceWorkspace.init(failing.allocator(), value.program, .{});
    defer workspace.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expect((try workspace.find("aéx", 0)) != null);
    try std.testing.expect((try workspace.find("\xffaéx", 1)) != null);
    try std.testing.expect(try workspace.fullMatch("aéx"));
    try std.testing.expectEqual(regex.PartialResult.partial, try workspace.partialMatch("a\xc3"));
    try std.testing.expect(!failing.has_induced_failure);
}

test "native Pike eligibility ignores the legacy slot arena ceiling" {
    const instructions = [_]regex.model.Instruction{.fail} ** 4097;
    var program = regex.Program{ .instructions = &instructions, .start = 0, .capture_count = 127 };
    try std.testing.expect(!pike.eligible(program));
    program.linear_bytes = true;
    try std.testing.expect(pike.eligible(program));
}

test "native Pike replacement routes directly and advances empty matches by byte" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(é+)" }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{ .max_execution_steps = 0, .linear_fallback = false });
    defer workspace.deinit();
    const replaced = try workspace.replaceAll("éé!é", "[$1]");
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("[éé]![é]", replaced);
    try std.testing.expect(workspace.backtrack_workspace == null);
    var empty = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "" }, .{});
    defer empty.deinit();
    var empty_workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, empty.program, .{});
    defer empty_workspace.deinit();
    const expanded = try empty_workspace.replaceAll("é", "|");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("|\xc3|\xa9|", expanded);
}

test "native Pike empty raw sets cannot report EOF partial matches" {
    const spans = [_]regex.AtomSpan{.{ .start = 0, .end = 1, .atom = .{ .byte_set = .{ 0, 0, 0, 0 } } }};
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = ".", .atoms = &spans }, .{});
    defer value.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
    defer workspace.deinit();
    try std.testing.expect((try workspace.find("a", 0)) == null);
    try std.testing.expectEqual(regex.PartialResult.none, try workspace.partialMatch(""));
}

test "native Pike request budget interrupts long execution and permits workspace reuse" {
    const io = std.testing.io;
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(?:a|aa)*b" }, .{});
    defer value.deinit();
    var workspace = try regex.Workspace.init(std.testing.allocator, value.program);
    defer workspace.deinit();
    try std.testing.expectError(error.Timeout, workspace.matchesWithBudget(value.program, "aab", .{
        .io = io,
        .deadline = .{ .clock = .awake, .raw = .fromNanoseconds(-1) },
    }));
    try std.testing.expectEqual(@as(usize, 0), workspace.stats.states_visited);
    const Probe = struct {
        calls: usize = 0,
        var active: ?*@This() = null;
        fn check(_: ?*anyopaque) std.Io.Cancelable!void {
            const self = active.?;
            self.calls += 1;
            if (self.calls == 3) return error.Canceled;
        }
    };
    var probe = Probe{};
    Probe.active = &probe;
    defer Probe.active = null;
    var vtable = io.vtable.*;
    vtable.checkCancel = Probe.check;
    const canceled_io = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var input: [32768]u8 = undefined;
    @memset(&input, 'a');
    try std.testing.expectError(error.Canceled, workspace.matchesWithBudget(value.program, &input, .{ .io = canceled_io }));
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expect(workspace.stats.states_visited > 0);
    try std.testing.expect(workspace.native_pike.?.stats.byte_steps > 0 and workspace.native_pike.?.stats.byte_steps < input.len);
    input[input.len - 1] = 'b';
    try std.testing.expect(workspace.matches(value.program, &input));
    try std.testing.expect(try workspace.matchesWithBudget(value.program, &input, .{ .io = io }));
    try std.testing.expect(workspace.dfa == null);
}

test "native Pike request deadline expires during evaluation with deterministic clock" {
    const io = std.testing.io;
    const Clock = struct {
        calls: usize = 0,
        var active: ?*@This() = null;
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .awake);
            const self = active.?;
            self.calls += 1;
            return .fromNanoseconds(if (self.calls < 3) 0 else 2);
        }
    };
    var clock = Clock{};
    Clock.active = &clock;
    defer Clock.active = null;
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    const timed_io = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(?:a|aa)*b" }, .{});
    defer value.deinit();
    var workspace = try regex.Workspace.init(std.testing.allocator, value.program);
    defer workspace.deinit();
    var input: [32768]u8 = undefined;
    @memset(&input, 'a');
    try std.testing.expectError(error.Timeout, workspace.matchesWithBudget(value.program, &input, .{
        .io = timed_io,
        .deadline = .{ .clock = .awake, .raw = .fromNanoseconds(1) },
    }));
    try std.testing.expectEqual(@as(usize, 3), clock.calls);
    try std.testing.expect(workspace.stats.states_visited > 0);
    try std.testing.expect(workspace.native_pike.?.stats.byte_steps > 0 and workspace.native_pike.?.stats.byte_steps < input.len);
    try std.testing.expect(workspace.matches(value.program, "aab"));
}

test "native Pike request budget interrupts the first long nullable closure" {
    const io = std.testing.io;
    const Probe = struct {
        calls: usize = 0,
        var active: ?*@This() = null;
        fn check(_: ?*anyopaque) std.Io.Cancelable!void {
            const self = active.?;
            self.calls += 1;
            if (self.calls == 2) return error.Canceled;
        }
    };
    var probe = Probe{};
    Probe.active = &probe;
    defer Probe.active = null;
    var vtable = io.vtable.*;
    vtable.checkCancel = Probe.check;
    const canceled_io = std.Io{ .userdata = io.userdata, .vtable = &vtable };
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(?:a?){1000}" }, .{});
    defer value.deinit();
    var workspace = try regex.Workspace.init(std.testing.allocator, value.program);
    defer workspace.deinit();
    try std.testing.expectError(error.Canceled, workspace.matchesWithBudget(value.program, "", .{ .io = canceled_io }));
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(usize, 256), workspace.native_pike.?.stats.closure_steps);
    try std.testing.expectEqual(@as(usize, 0), workspace.native_pike.?.stats.byte_steps);
    try std.testing.expect(workspace.matches(value.program, ""));
}

test "native Pike explicit frames support flat nullable programs without execution allocation" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(?:a?){1000}" }, .{});
    defer value.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var workspace = try regex.Workspace.init(failing.allocator(), value.program);
    defer workspace.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(workspace.matches(value.program, ""));
    const stats = workspace.native_pike.?.stats;
    try std.testing.expect(stats.max_closure_depth > (regex.Limits{}).max_depth);
    try std.testing.expect(stats.max_closure_depth <= value.program.instructions.len + 1);
    try std.testing.expectEqual(regex.PartialResult.full, workspace.partialMatch(value.program, "aaa"));
    try std.testing.expect(try workspace.matchesWithBudget(value.program, "aaaa", .{ .io = std.testing.io }));
    try std.testing.expect(!failing.has_induced_failure);
}

test "native Pike explicit frames retain same start capture priority across long save chains" {
    for ([_]struct { tail: []const u8, first: []const u8, second: []const u8 }{
        .{ .tail = "(a|aa)(a?)", .first = "a", .second = "a" },
        .{ .tail = "(aa|a)(a?)", .first = "aa", .second = "" },
    }) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ "()" ** 96, case.tail });
        defer std.testing.allocator.free(source);
        var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{});
        defer value.deinit();
        var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
        defer workspace.deinit();
        const match = (try workspace.find("aa", 0)).?;
        try std.testing.expectEqualStrings(case.first, match.group("aa", 97).?);
        try std.testing.expectEqualStrings(case.second, match.group("aa", 98).?);
        try std.testing.expect(workspace.pike_workspace.?.stats.max_closure_depth > 64);
        try std.testing.expect(try workspace.fullMatch("aa"));
    }
}

test "native Pike explicit capture reset frames restore sibling branches" {
    const instructions = [_]regex.model.Instruction{
        .accept,
        .{ .save = .{ .slot = 1, .next = 0 } },
        .{ .save = .{ .slot = 3, .next = 1 } },
        .{ .literal_byte = .{ .value = 'b', .next = 2 } },
        .{ .save = .{ .slot = 2, .next = 8 } },
        .{ .reset_captures = .{ .first = 2, .last = 4, .next = 3 } },
        .{ .split = .{ .left = 4, .right = 5 } },
        .{ .save = .{ .slot = 0, .next = 6 } },
        .{ .literal_byte = .{ .value = 'a', .next = 2 } },
    };
    const program = regex.Program{
        .instructions = &instructions,
        .start = 7,
        .body = 6,
        .capture_count = 1,
        .linear_bytes = true,
        .first = .{ .ascii = .{ 0, (@as(u64, 1) << ('a' - 64)) | (@as(u64, 1) << ('b' - 64)) } },
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var workspace = try pike.Workspace.init(failing.allocator(), program);
    defer workspace.deinit();
    failing.fail_index = failing.alloc_index;
    const first = (try workspace.find(program, "a", 0)).?;
    try std.testing.expectEqual(@as(usize, 0), first.slots[2]);
    try std.testing.expectEqual(@as(usize, 1), first.slots[3]);
    const second = (try workspace.find(program, "b", 0)).?;
    try std.testing.expectEqual(std.math.maxInt(usize), second.slots[2]);
    try std.testing.expectEqual(@as(usize, 1), second.slots[3]);
    try std.testing.expect(try workspace.fullMatchWithBudget(program, "a", .{ .io = std.testing.io }));
    try std.testing.expect(!failing.has_induced_failure);
}

test "native Pike explicit frames and budgeted execution release every failed allocation" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var value = try regex.Regex.initBridged(gpa, .{ .source = "(?:(a?)|b){3}x" }, .{});
            defer value.deinit();
            var workspace = try regex.Workspace.init(gpa, value.program);
            defer workspace.deinit();
            try std.testing.expect(try workspace.matchesWithBudget(value.program, "aabx", .{ .io = std.testing.io }));
            try std.testing.expectEqual(regex.PartialResult.partial, workspace.partialMatch(value.program, "aab"));
            var search = try regex.ReplaceWorkspace.init(gpa, value.program, .{});
            defer search.deinit();
            try std.testing.expect((try search.find("aabx", 0)) != null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}

test "native Pike runtime workspace rejects longest while legacy retains POSIX priority" {
    var native = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "a|aa" }, .{});
    defer native.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.UnsupportedRegexFeature, regex.ReplaceWorkspace.init(failing.allocator(), native.program, .{ .longest = true }));
    try std.testing.expect(!failing.has_induced_failure);
    var legacy = try regex.Regex.init(std.testing.allocator, "a|aa", .{ .longest = true });
    defer legacy.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, legacy.program, .{ .longest = true });
    defer workspace.deinit();
    const match = (try workspace.find("aa", 0)).?;
    try std.testing.expectEqual(@as(usize, 2), match.end);
}

fn asciiWhitespaceMask() [4]u64 {
    var mask = [_]u64{0} ** 4;
    for ([_]u8{ 9, 11, 12, 13, 32 }) |byte| mask[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
    return mask;
}

test "native Pike mandatory ASCII pairs reject complete four MiB absence before starting threads" {
    const spans = [_]regex.AtomSpan{
        .{ .start = 0, .end = 1, .atom = .{ .byte_set = asciiWhitespaceMask() } },
        .{ .start = 1, .end = 2, .atom = .{ .byte_set = asciiWhitespaceMask() } },
    };
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "..", .atoms = &spans }, .{});
    defer value.deinit();
    var fast = try pike.Workspace.init(std.testing.allocator, value.program);
    defer fast.deinit();
    try std.testing.expect(fast.ascii_pair != null);
    var baseline = try pike.Workspace.init(std.testing.allocator, value.program);
    const saved = baseline.ascii_pair;
    baseline.ascii_pair = null;
    defer {
        baseline.ascii_pair = saved;
        baseline.deinit();
    }
    const input = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(input);
    @memset(input, 0xff);
    var at: usize = 64;
    while (at < input.len) : (at += 128) input[at] = ' ';
    try std.testing.expect((try fast.find(value.program, input, 0)) == null);
    try std.testing.expect((try baseline.find(value.program, input, 0)) == null);
    try std.testing.expectEqual(input.len, fast.stats.byte_steps);
    try std.testing.expectEqual(@as(usize, 0), fast.stats.start_threads);
    try std.testing.expectEqual(@as(usize, 0), fast.stats.closure_steps);
    try std.testing.expect(baseline.stats.start_threads > 0);
    for ([_]u8{ 9, 11, 12, 13, 32 }) |first| {
        for ([_]u8{ 9, 11, 12, 13, 32 }) |second| {
            var bytes: [160]u8 = @splat(0xff);
            bytes[127] = first;
            bytes[128] = second;
            const left = (try fast.find(value.program, &bytes, 0)).?;
            const right = (try baseline.find(value.program, &bytes, 0)).?;
            try std.testing.expectEqual(@as(usize, 127), left.start);
            try std.testing.expectEqual(@as(usize, 129), left.end);
            try std.testing.expectEqual(left.start, right.start);
            try std.testing.expectEqual(left.end, right.end);
        }
    }
}

test "native Pike mandatory ASCII pairs retain every offset capture and vector tail" {
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(a)(b)" }, .{});
    defer value.deinit();
    var fast = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
    defer fast.deinit();
    var baseline = try regex.ReplaceWorkspace.init(std.testing.allocator, value.program, .{});
    const saved = baseline.pike_workspace.?.ascii_pair;
    baseline.pike_workspace.?.ascii_pair = null;
    defer {
        baseline.pike_workspace.?.ascii_pair = saved;
        baseline.deinit();
    }
    try std.testing.expect(fast.pike_workspace.?.ascii_pair != null);
    for ([_]usize{ 0, 15, 16, 31, 32, 63, 64, 127, 128, 158 }) |at| {
        var bytes: [160]u8 = @splat(0xff);
        bytes[at] = 'a';
        bytes[at + 1] = 'b';
        for (0..bytes.len + 1) |from| {
            const left = try fast.find(&bytes, from);
            const right = try baseline.find(&bytes, from);
            try std.testing.expectEqual(left == null, right == null);
            if (left) |found| {
                try std.testing.expectEqual(at, found.start);
                try std.testing.expectEqual(at + 2, found.end);
                try std.testing.expectEqualSlices(usize, found.slots, right.?.slots);
                try std.testing.expectEqualStrings("a", found.group(&bytes, 1).?);
                try std.testing.expectEqualStrings("b", found.group(&bytes, 2).?);
            }
        }
    }
    for ([_][]const u8{ "", "a", "ab", "éab", "\xffab\x80", "xab" }) |input| {
        try std.testing.expectEqual(try baseline.fullMatch(input), try fast.fullMatch(input));
        try std.testing.expectEqual(try baseline.partialMatch(input), try fast.partialMatch(input));
    }
}

test "native Pike mandatory ASCII pairs preserve source and word predicates" {
    const spans = [_]regex.AtomSpan{
        .{ .start = 0, .end = 1, .atom = .{ .assertion = .{ .kind = .word_start_half_ascii } } },
        .{ .start = 5, .end = 6, .atom = .{ .assertion = .{ .kind = .word_end_half_ascii } } },
    };
    var word = try regex.Regex.initBridged(std.testing.allocator, .{ .source = ".(ab).", .atoms = &spans }, .{});
    defer word.deinit();
    var workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, word.program, .{});
    defer workspace.deinit();
    try std.testing.expect(workspace.pike_workspace.?.ascii_pair != null);
    const found = (try workspace.find("xab! ab", 0)).?;
    try std.testing.expectEqual(@as(usize, 5), found.start);
    try std.testing.expectEqualStrings("ab", found.group("xab! ab", 1).?);
    var anchored = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "^ab$" }, .{});
    defer anchored.deinit();
    var anchored_workspace = try regex.ReplaceWorkspace.init(std.testing.allocator, anchored.program, .{});
    defer anchored_workspace.deinit();
    try std.testing.expect(anchored_workspace.pike_workspace.?.ascii_pair != null);
    try std.testing.expect((try anchored_workspace.find("xab", 0)) == null);
    try std.testing.expect((try anchored_workspace.find("abx", 0)) == null);
    try std.testing.expect((try anchored_workspace.find("ab", 0)) != null);
    for ([_][]const u8{ "a", "a?", "a|ab", "[a-z]+b", "猫a" }) |source| {
        var rejected = try regex.Regex.initBridged(std.testing.allocator, .{ .source = source }, .{});
        defer rejected.deinit();
        var rejected_workspace = try pike.Workspace.init(std.testing.allocator, rejected.program);
        defer rejected_workspace.deinit();
        try std.testing.expect(rejected_workspace.ascii_pair == null);
    }
}

test "native Pike mandatory ASCII pair allocation failures and repeated searches retain ownership" {
    const Harness = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var value = try regex.Regex.initBridged(gpa, .{ .source = "(ab)" }, .{});
            defer value.deinit();
            var workspace = try regex.ReplaceWorkspace.init(gpa, value.program, .{});
            defer workspace.deinit();
            try std.testing.expect(workspace.pike_workspace.?.ascii_pair != null);
            const found = (try workspace.find("\xffab", 0)).?;
            try std.testing.expectEqualStrings("ab", found.group("\xffab", 1).?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
    var value = try regex.Regex.initBridged(std.testing.allocator, .{ .source = "(ab)" }, .{});
    defer value.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var workspace = try regex.ReplaceWorkspace.init(failing.allocator(), value.program, .{});
    defer workspace.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expect((try workspace.find("ab", 0)) != null);
    try std.testing.expect((try workspace.find("\xffab", 1)) != null);
    try std.testing.expect((try workspace.find("a", 0)) == null);
    try std.testing.expect(try workspace.fullMatch("ab"));
    try std.testing.expectEqual(regex.PartialResult.partial, try workspace.partialMatch("a"));
    try std.testing.expect(!failing.has_induced_failure);
}
