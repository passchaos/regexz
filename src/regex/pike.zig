//! Linear-time leftmost-first search for linear (non-extended) programs.
//!
//! The backtracking VM in `replace.zig` needs capture slots and a work budget.
//! Linear programs can use this Pike-style thread list instead: work is
//! bounded by input bytes times program size, and thread order preserves
//! leftmost-first priority. Each thread carries its own capture slots, so the
//! search returns exact group boundaries without backtracking.
const std = @import("std");
const model = @import("model.zig");
const Program = @import("compile.zig").Program;
const newline = @import("newline.zig");
const prefilter = @import("prefilter.zig");
const native_assertions = @import("native_assertions.zig");
const budget_mod = @import("budget.zig");
const unset = std.math.maxInt(usize);

pub const Match = struct {
    start: usize,
    end: usize,
    /// Whole-match and group slots. Points into the workspace and is valid
    /// until the next `find` call.
    slots: []const usize,
};
const Thread = struct { pc: u32, start: usize, slots: []usize };
const ResetEntry = struct { slot: u16, old: usize };
const ClosureFrame = struct { index: usize, phase: usize = 0, old: usize = 0 };

fn NativeError(comptime budgeted: bool) type {
    return if (budgeted) model.Error || budget_mod.Error else model.Error;
}

/// Upper bound on slot-arena words (two lists of `instructions × slots`).
/// Programs with very many captures stay on the bounded backtracking VM.
const max_slot_words: usize = 1 << 20;

pub fn eligible(program: Program) bool {
    if (program.linear_bytes) return program.instructions.len != 0;
    if (program.extended) return false;
    const slot_count = 2 * (@as(usize, program.capture_count) + 1);
    if (slot_count > 256) return false;
    const instructions = program.instructions.len;
    if (instructions == 0 or instructions > max_slot_words / slot_count) return false;
    return true;
}

/// Deterministic work counters for native byte programs. Capture copies are
/// counted separately because their cost also depends on the capture count.
pub const Stats = struct {
    input_bytes: usize = 0,
    byte_steps: usize = 0,
    closure_steps: usize = 0,
    thread_steps: usize = 0,
    start_threads: usize = 0,
    capture_words: usize = 0,
    max_closure_depth: usize = 0,
};

/// Optional search prefilter for two mandatory adjacent ASCII consumers.
/// Assertions and captures keep their original Pike evaluation at candidates.
const AsciiPair = struct {
    first: prefilter.FirstFilter,
    second: prefilter.FirstFilter,

    const Consumer = struct { pc: usize, next: usize, first: model.FirstSet };

    fn consumer(program: Program, entry: usize, remaining: *usize) ?Consumer {
        var pc = entry;
        while (remaining.* != 0 and pc < program.instructions.len) {
            remaining.* -= 1;
            switch (program.instructions[pc]) {
                .save => |save| pc = save.next,
                .native_assertion => |assertion| pc = assertion.next,
                .assertion => |assertion| pc = assertion.next,
                .consume => |consume| {
                    if (!consume.byte_mode or !consume.set.ascii_only) return null;
                    return .{ .pc = pc, .next = consume.next, .first = .{ .ascii = consume.set.ascii } };
                },
                .literal_byte => |literal| {
                    if (literal.value >= 128) return null;
                    var first = model.FirstSet{};
                    first.ascii[literal.value >> 6] = @as(u64, 1) << @intCast(literal.value & 63);
                    return .{ .pc = pc, .next = literal.next, .first = first };
                },
                // A split, loop, optional atom or unknown opcode cannot prove
                // that both consumers occur on every matching path.
                else => return null,
            }
        }
        return null;
    }

    fn exact(filter: prefilter.FirstFilter) bool {
        return !filter.first.nonascii and !filter.first.empty and
            (filter.range_count != 0 or (!filter.too_many and filter.count != 0));
    }

    fn maskCost(filter: prefilter.FirstFilter) usize {
        return if (filter.range_count != 0) 2 * @as(usize, filter.range_count) else filter.count;
    }

    fn plan(program: Program) ?AsciiPair {
        if (!program.linear_bytes or program.first.empty) return null;
        var remaining = program.instructions.len;
        const first = consumer(program, program.body, &remaining) orelse return null;
        const second = consumer(program, first.next, &remaining) orelse return null;
        if (first.pc == second.pc) return null;
        var result = AsciiPair{
            .first = prefilter.FirstFilter.init(first.first),
            .second = prefilter.FirstFilter.init(second.first),
        };
        if (!exact(result.first) or !exact(result.second)) return null;
        if (comptime prefilter.wide_scan) {
            // Small exact splat lists can cover twice as many lanes. Keep
            // compact range masks when their comparison cost is lower.
            if (!result.first.too_many and !result.second.too_many and
                @as(usize, result.first.count) + result.second.count <=
                    2 * (maskCost(result.first) + maskCost(result.second)))
            {
                result.first.range_count = 0;
                result.second.range_count = 0;
            }
        }
        return result;
    }

    fn indexOf(self: *const AsciiPair, input: []const u8, start: usize) ?usize {
        if (start >= input.len) return null;
        if (comptime prefilter.wide_scan) {
            if (self.first.range_count == 0 and self.second.range_count == 0) return self.indexOfWide(input, start);
        }
        return self.indexOfNarrow(input, start);
    }

    noinline fn indexOfWide(self: *const AsciiPair, input: []const u8, start: usize) ?usize {
        defer asm volatile ("vzeroupper" ::: .{ .memory = true });
        var offset = start;
        while (input.len - offset >= 33) : (offset += 32) {
            const first: @Vector(32, u8) = input[offset..][0..32].*;
            const second: @Vector(32, u8) = input[offset + 1 ..][0..32].*;
            const mask = self.first.memberMask32(first) & self.second.memberMask32(second);
            if (@reduce(.Or, mask)) {
                const bits: u32 = @bitCast(mask);
                return offset + @ctz(bits);
            }
        }
        return self.indexOfNarrow(input, offset);
    }

    fn indexOfNarrow(self: *const AsciiPair, input: []const u8, start: usize) ?usize {
        var offset = start;
        while (input.len - offset >= 17) : (offset += 16) {
            const first: @Vector(16, u8) = input[offset..][0..16].*;
            const second: @Vector(16, u8) = input[offset + 1 ..][0..16].*;
            const mask = self.first.memberMask(first) & self.second.memberMask(second);
            if (@reduce(.Or, mask)) {
                const bits: u16 = @bitCast(mask);
                return offset + @ctz(bits);
            }
        }
        while (input.len - offset >= 2) : (offset += 1) {
            if (self.first.first.allowsByte(input[offset]) and
                self.second.first.allowsByte(input[offset + 1])) return offset;
        }
        return null;
    }
};

fn position(input: []const u8, offset: usize, newline_mode: model.Newline) struct { start: bool, end: bool, final_newline: bool, line_before: bool, line_after: bool, previous: ?u21, next: ?u21 } {
    return .{
        .start = offset == 0,
        .end = offset == input.len,
        .final_newline = newline.final(input, offset, input.len, newline_mode),
        .line_before = newline.before(input, offset, newline_mode),
        .line_after = newline.after(input, offset, newline_mode),
        .previous = if (offset == 0) null else input[offset - 1],
        .next = if (offset == input.len) null else input[offset],
    };
}

fn isWord(rune: ?u21) bool {
    const value = rune orelse return false;
    return value == '_' or (value >= 'a' and value <= 'z') or (value >= 'A' and value <= 'Z') or (value >= '0' and value <= '9');
}

fn allows(context: anytype, assertion: model.Assertion) bool {
    const boundary = isWord(context.previous) != isWord(context.next);
    return switch (assertion) {
        .start_text, .start_match => context.start,
        .end_text => context.end,
        .end_text_or_newline => context.end or context.final_newline,
        .start_line => context.start or context.line_before,
        .end_line => context.end or context.line_after,
        .word_boundary, .word_boundary_unicode => boundary,
        .no_word_boundary, .no_word_boundary_unicode => !boundary,
        // Grapheme boundary assertions are extended-only and evaluated by the
        // backtracking VM.
        .grapheme_boundary, .no_grapheme_boundary, .word_boundary_uax29, .no_word_boundary_uax29, .sentence_boundary, .no_sentence_boundary, .word_start, .no_word_start, .word_end, .no_word_end, .word_start_unicode, .no_word_start_unicode, .word_end_unicode, .no_word_end_unicode => false,
        .not_after_cr => context.previous != '\r',
    };
}

fn runeAt(input: []const u8, offset: usize) ?struct { value: u21, len: usize } {
    if (offset >= input.len) return null;
    const byte = input[offset];
    if (byte < 0x80) return .{ .value = byte, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return null;
    if (len > input.len - offset) return null;
    const value = std.unicode.utf8Decode(input[offset..][0..len]) catch return null;
    return .{ .value = value, .len = len };
}

fn runeLenAt(input: []const u8, offset: usize) usize {
    if (offset >= input.len) return 1;
    if (input[offset] < 0x80) return 1;
    return if (runeAt(input, offset)) |rune| rune.len else 1;
}

pub const Workspace = struct {
    allocator: std.mem.Allocator,
    current: []Thread,
    next: []Thread,
    slot_a: []usize,
    slot_b: []usize,
    current_used: usize = 0,
    next_used: usize = 0,
    scratch: []usize,
    best_slots: []usize,
    slot_count: usize,
    reset_trail: std.ArrayList(ResetEntry) = .empty,
    seen: []u32,
    epoch: u32 = 0,
    first_filter: prefilter.FirstFilter,
    stats: Stats = .{},
    native_mode: bool = false,
    partial: bool = false,
    closure_frames: []ClosureFrame = &.{},
    ascii_pair: ?*AsciiPair = null,

    pub fn init(allocator: std.mem.Allocator, program: Program) std.mem.Allocator.Error!Workspace {
        const instructions = program.instructions.len;
        const slot_count = 2 * (@as(usize, program.capture_count) + 1);
        const slot_words = std.math.mul(usize, instructions, slot_count) catch return error.OutOfMemory;
        const current = try allocator.alloc(Thread, instructions);
        errdefer allocator.free(current);
        const next = try allocator.alloc(Thread, instructions);
        errdefer allocator.free(next);
        const slot_a = try allocator.alloc(usize, slot_words);
        errdefer allocator.free(slot_a);
        const slot_b = try allocator.alloc(usize, slot_words);
        errdefer allocator.free(slot_b);
        const scratch = try allocator.alloc(usize, slot_count);
        errdefer allocator.free(scratch);
        const best_slots = try allocator.alloc(usize, slot_count);
        errdefer allocator.free(best_slots);
        @memset(best_slots, unset);
        const seen = try allocator.alloc(u32, instructions);
        errdefer allocator.free(seen);
        @memset(seen, 0);
        const closure_frames: []ClosureFrame = if (program.linear_bytes)
            try allocator.alloc(ClosureFrame, std.math.add(usize, instructions, 1) catch return error.OutOfMemory)
        else
            &.{};
        errdefer allocator.free(closure_frames);
        var reset_trail: std.ArrayList(ResetEntry) = .empty;
        errdefer reset_trail.deinit(allocator);
        if (program.linear_bytes) {
            var has_resets = false;
            for (program.instructions) |instruction| {
                has_resets = has_resets or instruction == .reset_captures;
            }
            if (has_resets) {
                // Only clearing a set slot needs a restoration entry. At
                // most slot_count values arrive with the thread, and each
                // visited save creates one more value on the active path.
                // This bounds the trail by captures + instructions, even
                // when nested resets cover overlapping capture ranges.
                const resets = std.math.add(usize, slot_count, instructions) catch return error.OutOfMemory;
                try reset_trail.ensureTotalCapacity(allocator, resets);
            }
        }
        var ascii_pair: ?*AsciiPair = null;
        if (AsciiPair.plan(program)) |plan| {
            const pair = try allocator.create(AsciiPair);
            pair.* = plan;
            ascii_pair = pair;
        }
        return .{
            .allocator = allocator,
            .current = current,
            .next = next,
            .slot_a = slot_a,
            .slot_b = slot_b,
            .scratch = scratch,
            .best_slots = best_slots,
            .slot_count = slot_count,
            .seen = seen,
            .first_filter = prefilter.FirstFilter.init(program.first),
            .reset_trail = reset_trail,
            .closure_frames = closure_frames,
            .ascii_pair = ascii_pair,
        };
    }

    pub fn deinit(self: *Workspace) void {
        self.allocator.free(self.current);
        self.allocator.free(self.next);
        self.allocator.free(self.slot_a);
        self.allocator.free(self.slot_b);
        self.allocator.free(self.scratch);
        self.allocator.free(self.best_slots);
        self.allocator.free(self.seen);
        self.allocator.free(self.closure_frames);
        if (self.ascii_pair) |pair| self.allocator.destroy(pair);
        self.reset_trail.deinit(self.allocator);
        self.* = undefined;
    }

    fn copySlots(self: *Workspace, region: []usize, used: *usize, slots: []const usize) model.Error![]usize {
        if (used.* + self.slot_count > region.len) return error.RegexLimitExceeded;
        const destination = region[used.*..][0..self.slot_count];
        @memcpy(destination, slots);
        if (self.native_mode) self.stats.capture_words +|= self.slot_count;
        used.* += self.slot_count;
        return destination;
    }

    /// Add `index` and its epsilon closure to `list`, preserving leftmost-first
    /// priority. `slots` is a mutable scratch buffer: saves are applied while
    /// walking the path and restored before returning, so sibling branches see
    /// the original captures.
    fn add(
        self: *Workspace,
        program: Program,
        list: []Thread,
        count: *usize,
        region: []usize,
        used: *usize,
        index: usize,
        start: usize,
        input: []const u8,
        offset: usize,
        slots: []usize,
    ) model.Error!void {
        if (self.seen[index] == self.epoch) return;
        self.seen[index] = self.epoch;
        if (self.native_mode) self.stats.closure_steps +|= 1;
        switch (program.instructions[index]) {
            .accept, .consume, .byte, .literal_byte, .literal_rune => {
                list[count.*] = .{
                    .pc = @intCast(index),
                    .start = start,
                    .slots = try self.copySlots(region, used, slots),
                };
                count.* += 1;
            },
            .star => |*star| {
                // Greedy: list the loop thread before its exit so it keeps
                // priority at the next position.
                list[count.*] = .{
                    .pc = @intCast(index),
                    .start = start,
                    .slots = try self.copySlots(region, used, slots),
                };
                count.* += 1;
                try self.add(program, list, count, region, used, star.next, start, input, offset, slots);
            },
            .split => |*split| {
                try self.add(program, list, count, region, used, split.left, start, input, offset, slots);
                try self.add(program, list, count, region, used, split.right, start, input, offset, slots);
            },
            .save => |*save| {
                const old = slots[save.slot];
                slots[save.slot] = offset;
                try self.add(program, list, count, region, used, save.next, start, input, offset, slots);
                slots[save.slot] = old;
            },
            .dispatch => |*dispatch| {
                for (program.dispatches[dispatch.table].branches) |branch| {
                    try self.add(program, list, count, region, used, branch, start, input, offset, slots);
                }
            },
            .reset_captures => |*reset| {
                const base = self.reset_trail.items.len;
                var slot = reset.first;
                while (slot < reset.last) : (slot += 1) {
                    try self.reset_trail.append(self.allocator, .{ .slot = slot, .old = slots[slot] });
                    slots[slot] = unset;
                }
                try self.add(program, list, count, region, used, reset.next, start, input, offset, slots);
                while (self.reset_trail.items.len > base) {
                    const entry = self.reset_trail.pop().?;
                    slots[entry.slot] = entry.old;
                }
            },
            .assertion => |*assertion| {
                if (allows(position(input, offset, program.newline), assertion.kind)) {
                    try self.add(program, list, count, region, used, assertion.next, start, input, offset, slots);
                }
            },
            .native_assertion => |assertion| {
                if (native_assertions.evaluate(assertion.value, program.ucp_word, input, offset)) {
                    try self.add(program, list, count, region, used, assertion.next, start, input, offset, slots);
                }
            },
            .fail => {},
            .lookahead => |*look| {
                const next = runeAt(input, offset);
                const matched = if (next) |rune| look.set.matches(rune.value) else false;
                if (matched != look.negative) {
                    try self.add(program, list, count, region, used, look.next, start, input, offset, slots);
                }
            },
            else => unreachable,
        }
    }

    fn nextEpoch(self: *Workspace) u32 {
        self.epoch +%= 1;
        if (self.epoch == 0) {
            @memset(self.seen, 0);
            self.epoch = 1;
        }
        return self.epoch;
    }

    fn pushFrame(self: *Workspace, count: *usize, index: usize) model.Error!void {
        if (count.* == self.closure_frames.len) return error.RegexLimitExceeded;
        self.closure_frames[count.*] = .{ .index = index };
        count.* += 1;
        self.stats.max_closure_depth = @max(self.stats.max_closure_depth, count.*);
    }

    /// The native closure uses the same ordered traversal, capture scratch
    /// and per-epoch deduplication as add. Explicit frames bound its stack by
    /// the program size, including long nullable chains with shallow syntax.
    /// Each retained frame owns its capture restoration and pending branch.
    fn addNative(
        self: *Workspace,
        program: *const Program,
        list: []Thread,
        count: *usize,
        region: []usize,
        used: *usize,
        index: usize,
        start: usize,
        input: []const u8,
        offset: usize,
        slots: []usize,
        comptime budgeted: bool,
        budget: if (budgeted) budget_mod.Budget else void,
    ) NativeError(budgeted)!void {
        var pending: usize = 0;
        try self.pushFrame(&pending, index);
        while (pending != 0) {
            const frame = &self.closure_frames[pending - 1];
            const instruction = program.instructions[frame.index];
            if (frame.phase == 0) {
                if (self.seen[frame.index] == self.epoch) {
                    pending -= 1;
                    continue;
                }
                self.seen[frame.index] = self.epoch;
                self.stats.closure_steps +|= 1;
                if (budgeted) {
                    if (self.stats.closure_steps & 255 == 0) try budget.check();
                }
                frame.phase = 1;
                switch (instruction) {
                    .accept, .byte, .literal_byte, .consume => {
                        list[count.*] = .{
                            .pc = @intCast(frame.index),
                            .start = start,
                            .slots = try self.copySlots(region, used, slots),
                        };
                        count.* += 1;
                        pending -= 1;
                    },
                    .split => |split| try self.pushFrame(&pending, split.left),
                    .save => |save| {
                        frame.old = slots[save.slot];
                        slots[save.slot] = offset;
                        try self.pushFrame(&pending, save.next);
                    },
                    .reset_captures => |reset| {
                        frame.old = self.reset_trail.items.len;
                        var slot = reset.first;
                        while (slot < reset.last) : (slot += 1) {
                            if (budgeted) {
                                if (slot & 255 == 0) try budget.check();
                            }
                            if (slots[slot] != unset) {
                                self.reset_trail.appendAssumeCapacity(.{ .slot = slot, .old = slots[slot] });
                                slots[slot] = unset;
                            }
                        }
                        try self.pushFrame(&pending, reset.next);
                    },
                    .dispatch => |dispatch| {
                        const branches = program.dispatches[dispatch.table].branches;
                        if (branches.len == 0) pending -= 1 else try self.pushFrame(&pending, branches[0]);
                    },
                    .assertion => |assertion| {
                        if (allows(position(input, offset, program.newline), assertion.kind)) {
                            frame.* = .{ .index = assertion.next };
                        } else pending -= 1;
                    },
                    .native_assertion => |assertion| {
                        if (native_assertions.evaluate(assertion.value, program.ucp_word, input, offset)) {
                            frame.* = .{ .index = assertion.next };
                        } else pending -= 1;
                    },
                    .fail => pending -= 1,
                    else => unreachable,
                }
                continue;
            }
            switch (instruction) {
                .split => |split| {
                    if (frame.phase == 1) {
                        frame.phase = 2;
                        try self.pushFrame(&pending, split.right);
                    } else pending -= 1;
                },
                .save => |save| {
                    slots[save.slot] = frame.old;
                    pending -= 1;
                },
                .reset_captures => {
                    while (self.reset_trail.items.len > frame.old) {
                        const entry = self.reset_trail.pop().?;
                        slots[entry.slot] = entry.old;
                    }
                    pending -= 1;
                },
                .dispatch => |dispatch| {
                    const branches = program.dispatches[dispatch.table].branches;
                    if (frame.phase < branches.len) {
                        const branch = branches[frame.phase];
                        frame.phase += 1;
                        try self.pushFrame(&pending, branch);
                    } else pending -= 1;
                },
                else => unreachable,
            }
        }
    }

    pub fn find(self: *Workspace, program: Program, input: []const u8, search_start: usize) model.Error!?Match {
        if (program.linear_bytes) return self.findNative(program, input, search_start, .search, false, {});
        self.native_mode = false;
        if (search_start > input.len) return null;
        var current_count: usize = 0;
        var next_count: usize = 0;
        var recorded: ?Match = null;
        var offset = search_start;
        self.current_used = 0;
        self.next_used = 0;
        // Continue the epoch sequence across calls so stale `seen` entries
        // from a previous search cannot suppress threads in this one.
        var current_epoch: u32 = self.nextEpoch();
        while (true) {
            self.epoch = current_epoch;
            if (recorded == null and current_count == 0 and program.skip_start) {
                // No carried threads: fast-forward to the next byte that can
                // begin a match.
                while (offset < input.len and !program.first.allowsByte(input[offset])) {
                    offset += if (input[offset] < 0x80) 1 else runeLenAt(input, offset);
                }
            }
            if (recorded == null) {
                const allowed = if (program.skip_start)
                    offset < input.len and program.first.allowsByte(input[offset])
                else
                    true;
                if (allowed) {
                    // New starts have lower priority than threads carried
                    // from earlier positions, so append them last.
                    @memset(self.scratch, unset);
                    self.scratch[0] = offset;
                    try self.add(
                        program,
                        self.current,
                        &current_count,
                        self.slot_a,
                        &self.current_used,
                        program.body,
                        offset,
                        input,
                        offset,
                        self.scratch,
                    );
                }
            }
            const next_epoch = self.nextEpoch();
            for (self.current[0..current_count]) |thread| {
                switch (program.instructions[thread.pc]) {
                    .accept => {
                        if (offset == thread.start and (program.notempty or
                            (program.notempty_atstart and thread.start == search_start))) continue;
                        @memcpy(self.best_slots, thread.slots);
                        self.best_slots[1] = offset;
                        recorded = .{ .start = thread.start, .end = offset, .slots = self.best_slots };
                        break;
                    },
                    .consume => |*consume| if (consume.set.matchAdvance(input, offset)) |next| {
                        try self.add(
                            program,
                            self.next,
                            &next_count,
                            self.slot_b,
                            &self.next_used,
                            consume.next,
                            thread.start,
                            input,
                            next,
                            thread.slots,
                        );
                    },
                    .byte => |next| {
                        if (offset < input.len) {
                            try self.add(
                                program,
                                self.next,
                                &next_count,
                                self.slot_b,
                                &self.next_used,
                                next,
                                thread.start,
                                input,
                                offset + 1,
                                thread.slots,
                            );
                        }
                    },
                    .literal_byte => |*literal| {
                        if (offset < input.len and input[offset] == literal.value) {
                            try self.add(
                                program,
                                self.next,
                                &next_count,
                                self.slot_b,
                                &self.next_used,
                                literal.next,
                                thread.start,
                                input,
                                offset + 1,
                                thread.slots,
                            );
                        }
                    },
                    .literal_rune => |*literal| if (runeAt(input, offset)) |rune| {
                        if (rune.value == literal.value) {
                            try self.add(
                                program,
                                self.next,
                                &next_count,
                                self.slot_b,
                                &self.next_used,
                                literal.next,
                                thread.start,
                                input,
                                offset + rune.len,
                                thread.slots,
                            );
                        }
                    },
                    .star => |*star| if (star.set.matchAdvance(input, offset)) |next| {
                        // Re-adding the star also re-adds its exit at the new
                        // offset.
                        try self.add(
                            program,
                            self.next,
                            &next_count,
                            self.slot_b,
                            &self.next_used,
                            thread.pc,
                            thread.start,
                            input,
                            next,
                            thread.slots,
                        );
                    },
                    else => unreachable,
                }
            }
            if (recorded != null and next_count == 0) return recorded;
            if (offset == input.len) return recorded;
            offset += runeLenAt(input, offset);
            const swap_threads = self.current;
            self.current = self.next;
            self.next = swap_threads;
            const swap_slots = self.slot_a;
            self.slot_a = self.slot_b;
            self.slot_b = swap_slots;
            self.current_used = self.next_used;
            self.next_used = 0;
            current_count = next_count;
            next_count = 0;
            current_epoch = next_epoch;
        }
    }

    pub fn fullMatch(self: *Workspace, program: Program, input: []const u8) model.Error!bool {
        return (try self.findNative(program, input, 0, .full, false, {})) != null;
    }

    pub fn fullMatchWithBudget(self: *Workspace, program: Program, input: []const u8, budget: budget_mod.Budget) NativeError(true)!bool {
        const matched = (try self.findNative(program, input, 0, .full, true, budget)) != null;
        try budget.check();
        return matched;
    }

    pub fn partialMatch(self: *Workspace, program: Program, input: []const u8) model.Error!model.PartialResult {
        if (try self.fullMatch(program, input)) return .full;
        return if (self.partial) .partial else .none;
    }

    const Mode = enum { search, full };

    fn findNative(
        self: *Workspace,
        program: Program,
        input: []const u8,
        search_start: usize,
        mode: Mode,
        comptime budgeted: bool,
        budget: if (budgeted) budget_mod.Budget else void,
    ) NativeError(budgeted)!?Match {
        self.native_mode = true;
        self.stats = .{ .input_bytes = input.len };
        self.partial = false;
        if (budgeted) try budget.check();
        if (search_start > input.len) return null;
        var current_count: usize = 0;
        var next_count: usize = 0;
        var recorded: ?Match = null;
        var offset = search_start;
        self.current_used = 0;
        self.next_used = 0;
        self.reset_trail.clearRetainingCapacity();
        // add restores all capture mutations before returning. New starts
        // only change slot zero, so even dense candidates do not reset the
        // entire capture buffer at every byte.
        @memset(self.scratch, unset);
        var current_epoch = self.nextEpoch();
        while (true) {
            if (budgeted) {
                if (self.stats.byte_steps != 0 and self.stats.byte_steps & 4095 == 0) try budget.check();
            }
            self.epoch = current_epoch;
            if (mode == .search and recorded == null and current_count == 0 and !program.first.empty) {
                const candidate = (if (self.ascii_pair) |pair|
                    pair.indexOf(input, offset)
                else
                    self.first_filter.indexOf(input, offset)) orelse {
                    self.stats.byte_steps +|= input.len - offset;
                    return null;
                };
                self.stats.byte_steps +|= candidate - offset;
                offset = candidate;
            }
            const start_allowed = if (mode == .full)
                offset == 0
            else
                program.first.empty or (offset < input.len and program.first.allowsByte(input[offset]));
            if (recorded == null and start_allowed and self.seen[program.body] != current_epoch) {
                self.scratch[0] = offset;
                self.stats.start_threads +|= 1;
                try self.addNative(&program, self.current, &current_count, self.slot_a, &self.current_used, program.body, offset, input, offset, self.scratch, budgeted, budget);
            }
            _ = self.nextEpoch();
            const next_epoch = self.epoch;
            for (self.current[0..current_count]) |thread| {
                self.stats.thread_steps +|= 1;
                const instruction = program.instructions[thread.pc];
                if (instruction == .accept) {
                    if (mode == .full and offset != input.len) continue;
                    if (offset == thread.start and (program.notempty or
                        (program.notempty_atstart and thread.start == search_start))) continue;
                    @memcpy(self.best_slots, thread.slots);
                    self.stats.capture_words +|= self.slot_count;
                    self.best_slots[1] = offset;
                    recorded = .{ .start = thread.start, .end = offset, .slots = self.best_slots };
                    break;
                }
                if (offset == input.len) {
                    self.partial = self.partial or switch (instruction) {
                        .consume => |consume| consume.set.ranges.len != 0 or
                            consume.set.ascii[0] != 0 or consume.set.ascii[1] != 0,
                        .byte, .literal_byte => true,
                        else => unreachable,
                    };
                    continue;
                }
                const continuation: ?usize = switch (instruction) {
                    .byte => |next| next,
                    .literal_byte => |literal| if (input[offset] == literal.value) literal.next else null,
                    .consume => |consume| blk: {
                        std.debug.assert(consume.byte_mode);
                        break :blk if (consume.set.matches(input[offset])) consume.next else null;
                    },
                    else => unreachable,
                };
                if (continuation) |next| {
                    try self.addNative(&program, self.next, &next_count, self.slot_b, &self.next_used, next, thread.start, input, offset + 1, thread.slots, budgeted, budget);
                }
            }
            if (recorded != null and next_count == 0) return recorded;
            if (offset == input.len) return recorded;
            if (mode == .full and next_count == 0) return null;
            offset += 1;
            self.stats.byte_steps +|= 1;
            const swap_threads = self.current;
            self.current = self.next;
            self.next = swap_threads;
            const swap_slots = self.slot_a;
            self.slot_a = self.slot_b;
            self.slot_b = swap_slots;
            self.current_used = self.next_used;
            self.next_used = 0;
            current_count = next_count;
            next_count = 0;
            current_epoch = next_epoch;
        }
    }
};
