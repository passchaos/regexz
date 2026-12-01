//! Ordered dominant-branch search with Unicode-safe fallback and boundaries.
const std = @import("std");

pub const Span = struct { start: usize, end: usize };

pub fn find(allocator: std.mem.Allocator, branch: anytype, input: []const u8, search_start: usize) ?Span {
    if (search_start >= input.len) return null;
    if (branch.prior.first.allowsByte(input[search_start])) return null;
    // Greedy optional prefix first: one prefix rune followed by a run.
    if (branch.prefix) |*prefix| {
        if (prefix.runeAt(allocator, input, search_start)) |prefix_len| {
            const next = search_start + prefix_len;
            // A non-ASCII rune is validated by `runEnd` itself, which
            // saves re-walking it; ASCII keeps the cheaper table gate so
            // failed prefix attempts do not enter the run scan.
            if (next < input.len and
                (input[next] >= 0x80 or branch.run.runeAt(allocator, input, next) != null))
            {
                const end = if (branch.cjk)
                    branch.run.runEndCjk(allocator, input, next)
                else
                    branch.run.runEndAsciiFirst(allocator, input, next);
                if (end > next) {
                    return .{ .start = search_start, .end = end };
                }
            }
        }
    }
    if (input[search_start] >= 0x80 or branch.run.runeAt(allocator, input, search_start) != null) {
        const end = if (branch.cjk)
            branch.run.runEndCjk(allocator, input, search_start)
        else
            branch.run.runEndAsciiFirst(allocator, input, search_start);
        if (end > search_start) {
            return .{ .start = search_start, .end = end };
        }
    }
    // The dominant branch failed and every earlier branch is ruled out;
    // try the following branches that have a direct scan.
    if (branch.later) |later_list| {
        if (!branch.later_first[input[search_start]]) return null;
        for (later_list) |*later| {
            switch (later.kind) {
                .single => {
                    // The direct scans use the ASCII tables; non-ASCII
                    // tokens stay on the DFA, which is faster for them.
                    if (input[search_start] >= 0x80) continue;
                    const len = later.run.runeAt(allocator, input, search_start) orelse continue;
                    const end = search_start + len;
                    return .{ .start = search_start, .end = end };
                },
                .run => {
                    if (input[search_start] >= 0x80) continue;
                    if (later.run.runeAt(allocator, input, search_start) == null) continue;
                    const end = later.run.runEnd(allocator, input, search_start);
                    return .{ .start = search_start, .end = end };
                },
                .prefix_run_tail => {
                    var pos = search_start;
                    if (later.prefix) |*prefix| {
                        if (prefix.runeAt(allocator, input, pos)) |len| pos += len;
                    }
                    if (pos >= input.len) continue;
                    // This earlier branch still needs a Unicode check. The
                    // general engine must decide it before later whitespace.
                    if (input[pos] >= 0x80) return null;
                    if (later.run.runeAt(allocator, input, pos) == null) continue;
                    var end = later.run.runEnd(allocator, input, pos);
                    if (later.tail) |*tail| end = tail.runEnd(allocator, input, end);
                    return .{ .start = search_start, .end = end };
                },
                .whitespace => {
                    // Try the collapsed whitespace branches in source
                    // order: `\s*[\r\n]+` through the last newline,
                    // `\s+(?!\S)` with one space of backtracking, then
                    // the bare `\s+`. A branch that cannot match falls
                    // through to the next one, and the plan ends in the
                    // general engine when none can.
                    const end = later.run.runEnd(allocator, input, search_start);
                    if (end == search_start) continue;
                    var match_end: usize = 0;
                    var matched = false;
                    if (later.newline_branch) {
                        var last_newline: ?usize = null;
                        var scan = search_start;
                        while (scan < end) : (scan += 1) {
                            if (input[scan] == '\n' or input[scan] == '\r') last_newline = scan;
                        }
                        if (last_newline) |at| {
                            match_end = at + 1;
                            matched = true;
                        }
                    }
                    if (!matched and later.lookahead_branch) {
                        // At the text end the lookahead succeeds; before
                        // text it needs a spare space to backtrack over.
                        if (end == input.len) {
                            match_end = end;
                            matched = true;
                        } else if (previousScalarStart(input, end)) |previous| {
                            if (previous > search_start) {
                                match_end = previous;
                                matched = true;
                            }
                        }
                    }
                    if (!matched and later.bare_branch) {
                        match_end = end;
                        matched = true;
                    }
                    if (!matched) continue;
                    return .{ .start = search_start, .end = match_end };
                },
            }
        }
    }
    return null;
}

fn previousScalarStart(input: []const u8, end: usize) ?usize {
    if (end == 0 or end > input.len) return null;
    if (input[end - 1] < 0x80) return end - 1;
    var start = end - 1;
    while (start > 0 and input[start] & 0xc0 == 0x80) start -= 1;
    const length = std.unicode.utf8ByteSequenceLength(input[start]) catch return null;
    if (start + length != end) return null;
    _ = std.unicode.utf8Decode(input[start..end]) catch return null;
    return start;
}
