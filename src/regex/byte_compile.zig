//! Lower complete Unicode atoms into the existing byte instruction graph.
//! Original instruction indices stay stable; trie states and branch chains
//! are appended, so captures and ordered quantifier exits keep their meaning.
const std = @import("std");
const model = @import("model.zig");
const Program = @import("compile.zig").Program;
const utf8 = @import("utf8_set.zig");

/// Compile-time work and final-program accounting, independent of execution.
pub const Stats = struct {
    unicode_atoms: usize = 0,
    automata_built: usize = 0,
    automata_cache_hits: usize = 0,
    trie_nodes: usize = 0,
    canonical_nodes: usize = 0,
    /// Physical retained arena capacity. This includes growth slack and
    /// depends on the backing allocator's ability to resize in place.
    scratch_capacity_bytes: usize = 0,
    projected_instructions: usize = 0,
    projected_program_bytes: usize = 0,
    emitted_instructions: usize = 0,
    charged_range_bytes: usize = 0,
};

const Cost = struct {
    instructions: usize = 0,
    range_bytes: usize = 0,

    fn add(self: Cost, other: Cost) model.Error!Cost {
        return .{
            .instructions = std.math.add(usize, self.instructions, other.instructions) catch return error.RegexLimitExceeded,
            .range_bytes = std.math.add(usize, self.range_bytes, other.range_bytes) catch return error.RegexLimitExceeded,
        };
    }

    fn bytes(self: Cost) model.Error!usize {
        const instructions = std.math.mul(usize, self.instructions, @sizeOf(model.Instruction)) catch return error.RegexLimitExceeded;
        return std.math.add(usize, instructions, self.range_bytes) catch return error.RegexLimitExceeded;
    }

    fn check(self: Cost, limits: model.Limits) model.Error!void {
        if (self.instructions > limits.max_instructions or self.instructions >= std.math.maxInt(u32)) return error.RegexLimitExceeded;
        const count = try self.bytes();
        if (limits.max_native_program_bytes) |maximum| {
            if (count > maximum) return error.RegexLimitExceeded;
        }
    }
};

const CacheKey = struct {
    values: []const model.Range = &.{},
    // Literal atoms use a value key because their temporary range slices
    // share a stack address. Materialized sets use stable slice identity.
    literal: u32 = std.math.maxInt(u32),

    fn ranges(value: []const model.Range) CacheKey {
        return .{ .values = value };
    }
};

const CacheContext = struct {
    pub fn hash(_: @This(), key: CacheKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, key.literal);
        if (key.literal == std.math.maxInt(u32)) {
            for (key.values) |range| {
                std.hash.autoHash(&hasher, range.first);
                std.hash.autoHash(&hasher, range.last);
            }
        }
        return hasher.final();
    }

    pub fn eql(_: @This(), left: CacheKey, right: CacheKey) bool {
        if (left.literal != right.literal) return false;
        if (left.literal != std.math.maxInt(u32)) return true;
        if (left.values.len != right.values.len) return false;
        if (left.values.ptr == right.values.ptr) return true;
        for (left.values, right.values) |a, b| {
            if (a.first != b.first or a.last != b.last) return false;
        }
        return true;
    }
};

const Cached = struct { automaton: utf8.Automaton, cost: Cost };

const EdgeContext = struct {
    pub fn hash(_: @This(), edges: []const utf8.Edge) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (edges) |edge| {
            const bytes = [_]u8{ edge.lo, edge.hi, @truncate(edge.next), @truncate(edge.next >> 8) };
            hasher.update(&bytes);
        }
        return hasher.final();
    }

    pub fn eql(_: @This(), left: []const utf8.Edge, right: []const utf8.Edge) bool {
        if (left.len != right.len) return false;
        for (left, right) |a, b| {
            if (a.lo != b.lo or a.hi != b.hi or a.next != b.next) return false;
        }
        return true;
    }
};

/// The set trie is acyclic, with children created after their parents.
/// Canonicalize suffixes bottom-up before emitting instructions: equal edge
/// lists have equal remaining byte languages, and adjacent ranges with the
/// same target can form one edge. This is confined to one Unicode atom, so
/// every shared suffix still ends at that atom's original continuation.
fn compact(gpa: std.mem.Allocator, automaton: utf8.Automaton) model.Error!utf8.Automaton {
    const mapped = try gpa.alloc(u16, automaton.nodes.len);
    defer gpa.free(mapped);
    @memset(mapped, utf8.dead);
    const nodes = try gpa.alloc(utf8.Node, automaton.nodes.len);
    defer gpa.free(nodes);
    // Registry keys borrow this fixed buffer; they stay valid while the
    // hash table grows. Only canonical edge lists are copied into it.
    const edges = try gpa.alloc(utf8.Edge, automaton.edges.len);
    defer gpa.free(edges);
    var maximum: usize = 0;
    for (automaton.nodes) |node| maximum = @max(maximum, node.count);
    const scratch = try gpa.alloc(utf8.Edge, maximum);
    defer gpa.free(scratch);
    var registry: std.HashMapUnmanaged([]const utf8.Edge, u16, EdgeContext, std.hash_map.default_max_load_percentage) = .empty;
    defer registry.deinit(gpa);
    var node_count: usize = 0;
    var edge_count: usize = 0;
    var state = automaton.nodes.len;
    while (state != 0) {
        state -= 1;
        const node = automaton.nodes[state];
        if (node.count == 0 and state != 0) continue; // Leaves use utf8.accept.
        var count: usize = 0;
        for (automaton.edges[node.start..][0..node.count]) |edge| {
            const target = if (edge.next == utf8.accept) utf8.accept else mapped[edge.next];
            std.debug.assert(target != utf8.dead);
            if (count != 0 and scratch[count - 1].next == target and
                @as(u16, scratch[count - 1].hi) + 1 == edge.lo)
            {
                scratch[count - 1].hi = edge.hi;
            } else {
                scratch[count] = .{ .lo = edge.lo, .hi = edge.hi, .next = target };
                count += 1;
            }
        }
        if (registry.get(scratch[0..count])) |existing| {
            mapped[state] = existing;
            continue;
        }
        if (node_count >= utf8.accept) return error.RegexLimitExceeded;
        const id: u16 = @intCast(node_count);
        const key = edges[edge_count..][0..count];
        @memcpy(key, scratch[0..count]);
        try registry.put(gpa, key, id);
        nodes[node_count] = .{ .start = @intCast(edge_count), .count = @intCast(count) };
        node_count += 1;
        edge_count += count;
        mapped[state] = id;
    }
    const output_nodes = try gpa.dupe(utf8.Node, nodes[0..node_count]);
    errdefer gpa.free(output_nodes);
    const output_edges = try gpa.dupe(utf8.Edge, edges[0..edge_count]);
    // Preserve Automaton's root-at-zero API by swapping canonical root and
    // state zero. Edge slices themselves keep their stable node offsets.
    const root = mapped[0];
    std.mem.swap(utf8.Node, &output_nodes[0], &output_nodes[root]);
    for (output_edges) |*edge| {
        if (edge.next == utf8.accept) continue;
        if (edge.next == 0) edge.next = root else if (edge.next == root) edge.next = 0;
    }
    return .{ .nodes = output_nodes, .edges = output_edges };
}

const Builder = struct {
    gpa: std.mem.Allocator,
    limits: model.Limits,
    stats: *Stats,
    scratch: std.heap.ArenaAllocator,
    cache: std.HashMapUnmanaged(CacheKey, Cached, CacheContext, std.hash_map.default_max_load_percentage) = .empty,
    instructions: std.ArrayList(model.Instruction) = .empty,
    ranges: std.ArrayList([]model.Range) = .empty,
    keep_ranges: bool = false,
    actual: Cost = .{},

    fn deinit(self: *Builder) void {
        var values = self.cache.valueIterator();
        while (values.next()) |value| value.automaton.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.scratch.deinit();
        if (!self.keep_ranges) for (self.ranges.items) |ranges| self.gpa.free(ranges);
        self.ranges.deinit(self.gpa);
        self.instructions.deinit(self.gpa);
    }

    fn emit(self: *Builder, instruction: model.Instruction) model.Error!usize {
        const cost = try self.actual.add(.{ .instructions = 1 });
        try cost.check(self.limits);
        const index = self.instructions.items.len;
        try self.instructions.append(self.gpa, instruction);
        self.actual = cost;
        self.stats.emitted_instructions = self.instructions.items.len;
        return index;
    }

    fn byteRange(self: *Builder, lo: u8, hi: u8, next: usize) model.Error!model.Instruction {
        if (lo == hi) return .{ .literal_byte = .{ .value = lo, .next = next } };
        const cost = try self.actual.add(.{ .range_bytes = @sizeOf(model.Range) });
        try cost.check(self.limits);
        const ranges = try self.gpa.alloc(model.Range, 1);
        self.ranges.append(self.gpa, ranges) catch |err| {
            self.gpa.free(ranges);
            return err;
        };
        self.actual = cost;
        self.stats.charged_range_bytes = cost.range_bytes;
        ranges[0] = .{ .first = lo, .last = hi };
        var set = model.Set{ .ranges = ranges, .ascii_only = hi < 128 };
        var byte: usize = lo;
        while (byte <= @min(@as(usize, hi), 127)) : (byte += 1) {
            set.ascii[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
        }
        return .{ .consume = .{ .set = set, .next = next, .byte_mode = true } };
    }

    fn cached(self: *Builder, key: CacheKey, ranges: []const model.Range) model.Error!Cached {
        if (self.cache.get(key)) |existing| {
            self.stats.automata_cache_hits +|= 1;
            return existing;
        }
        if (!self.scratch.reset(.retain_capacity)) return error.OutOfMemory;
        const temporary = self.scratch.allocator();
        const trie = try utf8.build(temporary, ranges);
        const canonical = try compact(temporary, trie);
        self.stats.automata_built +|= 1;
        self.stats.trie_nodes +|= trie.nodes.len;
        self.stats.canonical_nodes +|= canonical.nodes.len;
        self.stats.scratch_capacity_bytes = @max(self.stats.scratch_capacity_bytes, self.scratch.queryCapacity());
        var cost = Cost{};
        for (canonical.nodes) |node| {
            const twice = std.math.mul(usize, node.count, 2) catch return error.RegexLimitExceeded;
            cost = try cost.add(.{ .instructions = if (twice == 0) 1 else twice - 1 });
        }
        for (canonical.edges) |edge| {
            if (edge.lo != edge.hi) cost = try cost.add(.{ .range_bytes = @sizeOf(model.Range) });
        }
        const nodes = try self.gpa.dupe(utf8.Node, canonical.nodes);
        errdefer self.gpa.free(nodes);
        const edges = try self.gpa.dupe(utf8.Edge, canonical.edges);
        errdefer self.gpa.free(edges);
        const value = Cached{ .automaton = .{ .nodes = nodes, .edges = edges }, .cost = cost };
        try self.cache.put(self.gpa, key, value);
        return value;
    }

    fn preflight(self: *Builder, program: Program) model.Error!Cost {
        var cost = Cost{ .instructions = program.instructions.len };
        for (program.instructions) |instruction| {
            if (instruction == .consume and instruction.consume.byte_mode) {
                const bytes = std.math.mul(usize, instruction.consume.set.ranges.len, @sizeOf(model.Range)) catch return error.RegexLimitExceeded;
                cost = try cost.add(.{ .range_bytes = bytes });
            }
        }
        if (program.ucp_word) |word| {
            const bytes = std.math.mul(usize, word.ranges.len, @sizeOf(model.Range)) catch return error.RegexLimitExceeded;
            cost = try cost.add(.{ .range_bytes = bytes });
        }
        self.actual = cost;
        self.stats.charged_range_bytes = cost.range_bytes;
        self.stats.projected_instructions = cost.instructions;
        self.stats.projected_program_bytes = try cost.bytes();
        try cost.check(self.limits);
        for (program.instructions) |instruction| {
            const expansion: Cost = switch (instruction) {
                .consume => |consume| if (!consume.byte_mode) blk: {
                    self.stats.unicode_atoms +|= 1;
                    var value = (try self.cached(CacheKey.ranges(consume.set.ranges), consume.set.ranges)).cost;
                    value.instructions -= 1; // Existing root slot is charged.
                    break :blk value;
                } else continue,
                .literal_rune => |literal| blk: {
                    self.stats.unicode_atoms +|= 1;
                    const ranges = [_]model.Range{.{ .first = literal.value, .last = literal.value }};
                    var value = (try self.cached(.{ .literal = literal.value }, &ranges)).cost;
                    value.instructions -= 1;
                    break :blk value;
                },
                .star => |star| blk: {
                    self.stats.unicode_atoms +|= 1;
                    break :blk (try self.cached(CacheKey.ranges(star.set.ranges), star.set.ranges)).cost;
                },
                .accept, .sub_accept, .ret, .byte, .literal_byte, .split, .save, .reset_captures, .dispatch, .assertion, .native_assertion, .fail => continue,
                else => return error.UnsupportedRegexFeature,
            };
            cost = try cost.add(expansion);
            self.stats.projected_instructions = cost.instructions;
            self.stats.projected_program_bytes = try cost.bytes();
            try cost.check(self.limits);
        }
        return cost;
    }

    fn atom(self: *Builder, root: usize, value: Cached, next: usize) model.Error!void {
        const automaton = value.automaton;
        const entries = try self.gpa.alloc(usize, automaton.nodes.len);
        defer self.gpa.free(entries);
        @memset(entries, std.math.maxInt(usize));
        entries[0] = root;
        for (automaton.nodes[1..], 1..) |node, state| {
            if (node.count != 0) entries[state] = try self.emit(.fail);
        }
        for (automaton.nodes, 0..) |node, state| {
            if (entries[state] == std.math.maxInt(usize)) continue;
            const edges = automaton.edges[node.start..][0..node.count];
            var branch = entries[state];
            if (edges.len == 0) {
                self.instructions.items[branch] = .fail;
                continue;
            }
            for (edges, 0..) |edge, index| {
                const target = if (edge.next == utf8.accept) next else entries[edge.next];
                const consume = try self.byteRange(edge.lo, edge.hi, target);
                if (index + 1 == edges.len) {
                    self.instructions.items[branch] = consume;
                } else {
                    const left = try self.emit(consume);
                    const right = try self.emit(.fail);
                    self.instructions.items[branch] = .{ .split = .{ .left = left, .right = right } };
                    branch = right;
                }
            }
        }
    }
};

/// The input borrows its existing slices. The returned program borrows new
/// slices from `gpa`, normally the compiler's arena; no input slice is freed.
pub fn lower(gpa: std.mem.Allocator, program: Program, limits: model.Limits) model.Error!Program {
    var stats = Stats{};
    return lowerWithStats(gpa, program, limits, &stats);
}

pub const Estimate = struct { instructions: usize, bytes: usize };

/// Estimate the final byte-expanded program cost without emitting it. This
/// lets a Rust-syntax caller apply an expansion policy to ordinary rune
/// programs, whose compact instructions would otherwise accept repetitions
/// that ripgrep rejects under its byte-expanded NFA budget. Returns null when
/// the program uses an opcode the byte lowering cannot model.
pub fn estimate(gpa: std.mem.Allocator, program: Program, limits: model.Limits) model.Error!?Estimate {
    var stats = Stats{};
    var builder = Builder{ .gpa = gpa, .limits = limits, .stats = &stats, .scratch = .init(gpa) };
    defer builder.deinit();
    const cost = builder.preflight(program) catch |err| switch (err) {
        error.UnsupportedRegexFeature => return null,
        else => return err,
    };
    return .{ .instructions = cost.instructions, .bytes = try cost.bytes() };
}

/// Same compiler with deterministic preflight, construction and byte counts.
pub fn lowerWithStats(gpa: std.mem.Allocator, program: Program, limits: model.Limits, stats: *Stats) model.Error!Program {
    stats.* = .{};
    if (program.instructions.len > limits.max_instructions or
        program.instructions.len >= std.math.maxInt(u32)) return error.RegexLimitExceeded;
    var builder = Builder{ .gpa = gpa, .limits = limits, .stats = stats, .scratch = .init(gpa) };
    defer builder.deinit();
    const projected = try builder.preflight(program);
    try builder.instructions.ensureTotalCapacityPrecise(gpa, projected.instructions);
    try builder.instructions.appendSlice(gpa, program.instructions);
    stats.emitted_instructions = builder.instructions.items.len;
    for (program.instructions, 0..) |instruction, index| {
        switch (instruction) {
            .consume => |consume| if (!consume.byte_mode) {
                try builder.atom(index, builder.cache.get(CacheKey.ranges(consume.set.ranges)).?, consume.next);
            },
            .literal_rune => |literal| {
                try builder.atom(index, builder.cache.get(.{ .literal = literal.value }).?, literal.next);
            },
            .star => |star| {
                const atom = try builder.emit(.fail);
                try builder.atom(atom, builder.cache.get(CacheKey.ranges(star.set.ranges)).?, index);
                builder.instructions.items[index] = .{ .split = .{ .left = atom, .right = star.next } };
            },
            .accept, .sub_accept, .ret, .byte, .literal_byte, .split, .save, .reset_captures, .dispatch, .assertion, .native_assertion, .fail => {},
            // Native sources have typed assertions and no extended opcodes.
            else => return error.UnsupportedRegexFeature,
        }
    }
    std.debug.assert(builder.actual.instructions == projected.instructions);
    std.debug.assert(builder.actual.range_bytes == projected.range_bytes);
    var result = program;
    result.instructions = try builder.instructions.toOwnedSlice(gpa);
    errdefer gpa.free(result.instructions);
    result.linear_bytes = true;
    result.dfa_eligible = false;
    result.first = try first(gpa, result);
    result.skip_start = !result.first.empty and result.first.selective();
    builder.keep_ranges = true;
    return result;
}

/// A conservative summary of the byte graph. Assertions may reject a
/// candidate, but ignoring them cannot hide an actual start.
pub fn first(gpa: std.mem.Allocator, program: Program) model.Error!model.FirstSet {
    const seen = try gpa.alloc(bool, program.instructions.len);
    defer gpa.free(seen);
    @memset(seen, false);
    var pending: std.ArrayList(usize) = .empty;
    defer pending.deinit(gpa);
    try pending.append(gpa, program.body);
    var result = model.FirstSet{};
    while (pending.pop()) |index| {
        if (seen[index]) continue;
        seen[index] = true;
        switch (program.instructions[index]) {
            .accept => result.empty = true,
            .byte => {
                result.ascii = .{ ~@as(u64, 0), ~@as(u64, 0) };
                result.nonascii = true;
            },
            .literal_byte => |literal| {
                if (literal.value < 128) {
                    result.ascii[literal.value >> 6] |= @as(u64, 1) << @intCast(literal.value & 63);
                } else result.nonascii = true;
            },
            .consume => |consume| {
                result.ascii[0] |= consume.set.ascii[0];
                result.ascii[1] |= consume.set.ascii[1];
                result.nonascii = result.nonascii or !consume.set.ascii_only;
            },
            .split => |split| {
                try pending.append(gpa, split.left);
                try pending.append(gpa, split.right);
            },
            .save => |save| try pending.append(gpa, save.next),
            .assertion => |assertion| try pending.append(gpa, assertion.next),
            .reset_captures => |reset| try pending.append(gpa, reset.next),
            .native_assertion => |assertion| try pending.append(gpa, assertion.next),
            .dispatch => |dispatch| try pending.appendSlice(gpa, program.dispatches[dispatch.table].branches),
            .fail => {},
            else => return error.UnsupportedRegexFeature,
        }
    }
    return result;
}

fn accepts(automaton: utf8.Automaton, input: []const u8) bool {
    var state: u16 = 0;
    for (input, 0..) |byte, index| {
        state = automaton.advance(state, byte);
        if (state == utf8.dead) return false;
        if (state == utf8.accept) return index + 1 == input.len;
    }
    return false;
}

test "native byte lowering shares equivalent UTF8 suffixes and adjacent lead ranges" {
    const ranges = [_]model.Range{.{ .first = 0x80, .last = 0xff }};
    var trie = try utf8.build(std.testing.allocator, &ranges);
    defer trie.deinit(std.testing.allocator);
    var canonical = try compact(std.testing.allocator, trie);
    defer canonical.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), canonical.nodes.len);
    try std.testing.expectEqual(@as(usize, 2), canonical.edges.len);
    const root = canonical.nodes[0];
    const lead = canonical.edges[root.start];
    try std.testing.expectEqual(@as(u8, 0xc2), lead.lo);
    try std.testing.expectEqual(@as(u8, 0xc3), lead.hi);
    for (0x7f..0x101) |value| {
        var bytes: [4]u8 = undefined;
        const length = try std.unicode.utf8Encode(@intCast(value), &bytes);
        try std.testing.expectEqual(value >= 0x80 and value <= 0xff, accepts(canonical, bytes[0..length]));
    }
}

test "native byte lowering canonical Rust word language preserves scalar and invalid bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try @import("parse.zig").parseBridged(arena.allocator(), .{ .source = "[\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]" }, .{});
    try std.testing.expect(parsed.root.* == .set);
    var trie = try utf8.build(std.testing.allocator, parsed.root.set.ranges);
    defer trie.deinit(std.testing.allocator);
    var canonical = try compact(std.testing.allocator, trie);
    defer canonical.deinit(std.testing.allocator);
    var nonleaf: usize = 0;
    for (trie.nodes) |node| nonleaf += @intFromBool(node.count != 0);
    try std.testing.expect(canonical.nodes.len < nonleaf);
    try std.testing.expect(canonical.edges.len < trie.edges.len / 2);
    // Two independent Unicode words must fit the normal instruction cap.
    try std.testing.expect(2 * (2 * canonical.edges.len - canonical.nodes.len) < (model.Limits{}).max_instructions);
    for (parsed.root.set.ranges) |range| {
        for ([_]u21{ range.first, range.last }) |rune| {
            var bytes: [4]u8 = undefined;
            const length = try std.unicode.utf8Encode(rune, &bytes);
            try std.testing.expect(accepts(canonical, bytes[0..length]));
            try std.testing.expectEqual(accepts(trie, bytes[0..length]), accepts(canonical, bytes[0..length]));
        }
    }
    var seed: u64 = 0x61d32e79;
    for (0..4096) |_| {
        seed = seed *% 6364136223846793005 +% 1;
        const rune: u21 = @intCast(seed % 0x110000);
        if (rune >= 0xd800 and rune <= 0xdfff) continue;
        var bytes: [4]u8 = undefined;
        const length = try std.unicode.utf8Encode(rune, &bytes);
        try std.testing.expectEqual(accepts(trie, bytes[0..length]), accepts(canonical, bytes[0..length]));
    }
    for ([_][]const u8{ &.{0x80}, &.{0xc3}, &.{ 0xc0, 0xaf }, &.{ 0xc1, 0x80 }, &.{ 0xe2, 0x82 }, &.{ 0xe0, 0x80, 0x80 }, &.{ 0xed, 0xa0, 0x80 }, &.{ 0xf0, 0x9f, 0x92 }, &.{ 0xf4, 0x90, 0x80, 0x80 }, &.{ 0xf5, 0x80, 0x80, 0x80 } }) |invalid| {
        try std.testing.expect(!accepts(canonical, invalid));
        try std.testing.expectEqual(accepts(trie, invalid), accepts(canonical, invalid));
    }
}
