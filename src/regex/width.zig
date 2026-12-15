//! Conservative maximum byte widths of final compiled instruction graphs.
//!
//! The graph is inspected after any caller-side instruction patching. Unknown
//! widths retain exhaustive lookbehind scans; they never tighten a bound.
const std = @import("std");
const model = @import("model.zig");
const Program = @import("compile.zig").Program;

pub const unknown = std.math.maxInt(usize);

pub fn hasLookbehind(program: Program) bool {
    for (program.instructions) |instruction| switch (instruction) {
        .lookaround => |look| if (look.behind) return true,
        .conditional_assert => |cond| if (cond.behind) return true,
        .lookbehind_non_atomic, .lookbehind_next => return true,
        else => {},
    };
    return false;
}

fn runeBytes(rune: u21) usize {
    return if (rune <= 0x7f) 1 else if (rune <= 0x7ff) 2 else if (rune <= 0xffff) 3 else 4;
}

fn setBytes(set: model.Set) usize {
    if (set.ranges.len == 0) return 0;
    var maximum: u21 = 0;
    for (set.ranges) |range| maximum = @max(maximum, range.last);
    return runeBytes(maximum);
}

fn initialWidth(instruction: model.Instruction) usize {
    return switch (instruction) {
        .byte, .literal_byte => 1,
        .literal_rune => |literal| runeBytes(literal.value),
        .consume => |consume| setBytes(consume.set),
        .accept,
        .sub_accept,
        .fail,
        .lookbehind_accept,
        .save,
        .assertion,
        .lookahead,
        .reset_captures,
        .split,
        .atomic,
        .lookaround,
        .conditional,
        .conditional_assert,
        .conditional_recursion,
        .lookbehind_non_atomic,
        .dispatch,
        .script_run_check,
        => 0,
        // References, unbounded atoms, position restoration and observable
        // control/callout effects cannot justify skipping candidate starts.
        // (*ACCEPT) can also bypass a lookbehind sub-run's target end.
        else => unknown,
    };
}

const Edge = struct { pc: usize, contributes: bool = true };

fn edgeAt(program: Program, pc: usize, index: usize) ?Edge {
    return switch (program.instructions[pc]) {
        .byte => |next| if (index == 0) .{ .pc = next } else null,
        inline .literal_byte,
        .literal_rune,
        .consume,
        .save,
        .assertion,
        .lookahead,
        .reset_captures,
        .script_run_check,
        => |value| if (index == 0) .{ .pc = value.next } else null,
        .split => |split| switch (index) {
            0 => .{ .pc = split.left },
            1 => .{ .pc = split.right },
            else => null,
        },
        .atomic => |atom| switch (index) {
            0 => .{ .pc = atom.child },
            1 => .{ .pc = atom.next },
            else => null,
        },
        .lookaround => |look| switch (index) {
            // Assertions consume no bytes. Still inspect their children so
            // unknown effects inside them preserve the exhaustive scan.
            0 => .{ .pc = look.child, .contributes = false },
            1 => .{ .pc = look.next },
            else => null,
        },
        inline .conditional, .conditional_recursion => |cond| switch (index) {
            0 => .{ .pc = cond.yes },
            1 => .{ .pc = cond.no },
            else => null,
        },
        .conditional_assert => |cond| switch (index) {
            0 => .{ .pc = cond.yes },
            1 => .{ .pc = cond.no },
            2 => .{ .pc = cond.child, .contributes = false },
            else => null,
        },
        .lookbehind_non_atomic => |look| switch (index) {
            0 => .{ .pc = look.child, .contributes = false },
            1 => .{ .pc = look.next },
            else => null,
        },
        .dispatch => |dispatch| blk: {
            if (dispatch.table >= program.dispatches.len) break :blk null;
            const branches = program.dispatches[dispatch.table].branches;
            break :blk if (index < branches.len) .{ .pc = branches[index] } else null;
        },
        else => null,
    };
}

fn takesMaximum(instruction: model.Instruction) bool {
    return switch (instruction) {
        .split, .conditional, .conditional_assert, .conditional_recursion, .dispatch => true,
        else => false,
    };
}

const State = enum { unseen, visiting, done };
const Frame = struct { pc: usize, edge: usize = 0, width: usize };

/// Return one maximum byte width per instruction, terminated by accept or
/// sub_accept. A non-atomic lookbehind body ends at lookbehind_accept instead
/// of including the outer continuation. The caller owns the returned slice.
/// Cycles and arithmetic overflow are conservatively unknown. Explicit DFS
/// frames bound host-stack use even for long serialized instruction chains.
pub fn analyze(allocator: std.mem.Allocator, program: Program) std.mem.Allocator.Error![]usize {
    const count = program.instructions.len;
    const widths = try allocator.alloc(usize, count);
    errdefer allocator.free(widths);
    @memset(widths, unknown);
    const states = try allocator.alloc(State, count);
    defer allocator.free(states);
    @memset(states, .unseen);
    const stack = try allocator.alloc(Frame, count);
    defer allocator.free(stack);

    for (0..count) |root| {
        if (states[root] == .done) continue;
        stack[0] = .{ .pc = root, .width = initialWidth(program.instructions[root]) };
        states[root] = .visiting;
        var depth: usize = 1;
        while (depth != 0) {
            const frame = &stack[depth - 1];
            if (edgeAt(program, frame.pc, frame.edge)) |edge| {
                if (edge.pc >= count) {
                    frame.width = unknown;
                    frame.edge += 1;
                    continue;
                }
                switch (states[edge.pc]) {
                    .unseen => {
                        stack[depth] = .{ .pc = edge.pc, .width = initialWidth(program.instructions[edge.pc]) };
                        states[edge.pc] = .visiting;
                        depth += 1;
                    },
                    .visiting => {
                        frame.width = unknown;
                        frame.edge += 1;
                    },
                    .done => {
                        const width = widths[edge.pc];
                        if (width == unknown) {
                            frame.width = unknown;
                        } else if (edge.contributes and frame.width != unknown) {
                            frame.width = if (takesMaximum(program.instructions[frame.pc]))
                                @max(frame.width, width)
                            else
                                std.math.add(usize, frame.width, width) catch unknown;
                        }
                        frame.edge += 1;
                    },
                }
            } else {
                widths[frame.pc] = frame.width;
                states[frame.pc] = .done;
                depth -= 1;
            }
        }
    }
    return widths;
}
