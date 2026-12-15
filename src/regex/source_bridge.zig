//! Typed atoms attached to exact byte spans in already normalized source.
//! Parsing still belongs to Parser; this module validates the sidecar and
//! applies line-consumption rules to the semantic AST before UTF-8 lowering.
const std = @import("std");
const m = @import("model.zig");
const classes = @import("classes.zig");

pub const Atom = m.NativeAtom;
pub const AtomSpan = struct { start: usize, end: usize, atom: Atom };
pub const Ban = struct { first: u8, second: ?u8 = null };
pub const Config = struct {
    line_ban: ?Ban = null,
    banned_byte: ?u8 = null,
};
pub const SourceBridge = struct {
    source: []const u8,
    atoms: []const AtomSpan = &.{},
    config: Config = .{},
};
pub const Error = m.Error || error{ BannedByteInPattern, LineTerminatorInPattern };

fn boundary(source: []const u8, offset: usize) bool {
    return offset == source.len or source[offset] & 0xc0 != 0x80;
}

pub fn validate(bridge: SourceBridge) m.Error!void {
    if (!std.unicode.utf8ValidateSlice(bridge.source)) return error.InvalidRegex;
    var previous: usize = 0;
    for (bridge.atoms) |span| {
        if (span.start < previous or span.start >= span.end or span.end > bridge.source.len or
            !boundary(bridge.source, span.start) or !boundary(bridge.source, span.end)) return error.InvalidRegex;
        previous = span.end;
    }
    if (bridge.config.banned_byte) |byte| if (byte >= 128) return error.InvalidRegex;
    if (bridge.config.line_ban) |ban| {
        if (ban.first >= 128 or (if (ban.second) |byte| byte >= 128 else false)) return error.InvalidRegex;
    }
}

fn create(gpa: std.mem.Allocator, value: m.Node) std.mem.Allocator.Error!*const m.Node {
    const node = try gpa.create(m.Node);
    node.* = value;
    return node;
}

fn byteMask(node: *const m.Node) ?[4]u64 {
    switch (node.*) {
        .native => |atom| return if (atom == .byte_set) atom.byte_set else null,
        .byte => return .{ ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0) },
        .set => |set| {
            if (!set.ascii_only) return null;
            return .{ set.ascii[0], set.ascii[1], 0, 0 };
        },
        else => return null,
    }
}

fn normalize(gpa: std.mem.Allocator, node: *const m.Node, limits: m.Limits) m.Error!*const m.Node {
    return switch (node.*) {
        .group => |child| normalize(gpa, child, limits),
        .capture => |capture| blk: {
            var value = capture;
            value.child = try normalize(gpa, capture.child, limits);
            break :blk try create(gpa, .{ .capture = value });
        },
        .repeat => |repeat| blk: {
            var value = repeat;
            value.child = try normalize(gpa, repeat.child, limits);
            break :blk try create(gpa, .{ .repeat = value });
        },
        .pair => |pair| blk: {
            const left = try normalize(gpa, pair.left, limits);
            const right = try normalize(gpa, pair.right, limits);
            if (left.* == .empty or left.* == .flag_change) break :blk right;
            if (right.* == .empty or right.* == .flag_change) break :blk left;
            break :blk try create(gpa, .{ .pair = .{ .left = left, .right = right } });
        },
        .alternate => |pair| blk: {
            const left = try normalize(gpa, pair.left, limits);
            const right = try normalize(gpa, pair.right, limits);
            // HIR folds an alternation of single Unicode atoms into a class.
            // Do this before checking literal bans or stripping terminators.
            if (left.* == .set and right.* == .set) {
                var ranges: std.ArrayList(m.Range) = .empty;
                defer ranges.deinit(gpa);
                try ranges.appendSlice(gpa, left.set.ranges);
                try ranges.appendSlice(gpa, right.set.ranges);
                const set = try classes.normalize(gpa, ranges.items, false, .none, limits.max_ranges);
                break :blk try create(gpa, .{ .set = set });
            }
            if (byteMask(left)) |a| if (byteMask(right)) |b| {
                var mask: [4]u64 = undefined;
                for (&mask, a, b) |*word, x, y| word.* = x | y;
                break :blk try create(gpa, .{ .native = .{ .byte_set = mask } });
            };
            break :blk try create(gpa, .{ .alternate = .{ .left = left, .right = right } });
        },
        else => node,
    };
}

fn checkBanned(node: *const m.Node, byte: u8) Error!void {
    switch (node.*) {
        .set => |set| {
            if (set.ranges.len == 1 and set.ranges[0].first == byte and set.ranges[0].last == byte)
                return error.BannedByteInPattern;
        },
        .native => |atom| if (atom == .byte_set) {
            const mask = atom.byte_set;
            var count: usize = 0;
            for (mask) |word| count += @popCount(word);
            if (count == 1 and mask[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) != 0)
                return error.BannedByteInPattern;
        },
        .group => |child| try checkBanned(child, byte),
        .capture => |capture| try checkBanned(capture.child, byte),
        .repeat => |repeat| try checkBanned(repeat.child, byte),
        inline .pair, .alternate => |pair| {
            try checkBanned(pair.left, byte);
            try checkBanned(pair.right, byte);
        },
        else => {},
    }
}

fn strip(gpa: std.mem.Allocator, node: *const m.Node, byte: u8, limits: m.Limits) Error!*const m.Node {
    return switch (node.*) {
        .set => |set| blk: {
            if (!set.matches(byte)) break :blk node;
            var ranges: std.ArrayList(m.Range) = .empty;
            defer ranges.deinit(gpa);
            for (set.ranges) |range| {
                if (byte < range.first or byte > range.last) {
                    try ranges.append(gpa, range);
                } else {
                    if (range.first < byte) try ranges.append(gpa, .{ .first = range.first, .last = byte - 1 });
                    if (byte < range.last) try ranges.append(gpa, .{ .first = @as(u21, byte) + 1, .last = range.last });
                }
            }
            if (ranges.items.len == 0) return error.LineTerminatorInPattern;
            break :blk try create(gpa, .{ .set = try classes.normalize(gpa, ranges.items, false, .none, limits.max_ranges) });
        },
        .native, .byte => blk: {
            var mask = byteMask(node) orelse break :blk node;
            if (mask[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) == 0) break :blk node;
            mask[byte >> 6] &= ~(@as(u64, 1) << @intCast(byte & 63));
            if (mask[0] | mask[1] | mask[2] | mask[3] == 0) return error.LineTerminatorInPattern;
            break :blk try create(gpa, .{ .native = .{ .byte_set = mask } });
        },
        .group => |child| strip(gpa, child, byte, limits),
        .capture => |capture| blk: {
            var value = capture;
            value.child = try strip(gpa, capture.child, byte, limits);
            break :blk try create(gpa, .{ .capture = value });
        },
        .repeat => |repeat| blk: {
            var value = repeat;
            value.child = try strip(gpa, repeat.child, byte, limits);
            break :blk try create(gpa, .{ .repeat = value });
        },
        .pair => |pair| try create(gpa, .{ .pair = .{
            .left = try strip(gpa, pair.left, byte, limits),
            .right = try strip(gpa, pair.right, byte, limits),
        } }),
        .alternate => |pair| try create(gpa, .{ .alternate = .{
            .left = try strip(gpa, pair.left, byte, limits),
            .right = try strip(gpa, pair.right, byte, limits),
        } }),
        else => node,
    };
}

fn collectCaptures(node: *const m.Node, nodes: []*const m.Node) void {
    switch (node.*) {
        .capture => |capture| {
            nodes[capture.index] = node;
            collectCaptures(capture.child, nodes);
        },
        .group => |child| collectCaptures(child, nodes),
        .repeat => |repeat| collectCaptures(repeat.child, nodes),
        inline .pair, .alternate => |pair| {
            collectCaptures(pair.left, nodes);
            collectCaptures(pair.right, nodes);
        },
        else => {},
    }
}

pub fn prepare(gpa: std.mem.Allocator, parsed: m.ParseResult, config: Config, limits: m.Limits) Error!m.ParseResult {
    // The bridge deliberately admits only regular syntax to this engine.
    if (parsed.extended or limits.auto_callout or limits.longest) return error.UnsupportedRegexFeature;
    var result = parsed;
    result.root = try normalize(gpa, parsed.root, limits);
    if (config.banned_byte) |byte| try checkBanned(result.root, byte);
    if (config.line_ban) |ban| {
        result.root = try strip(gpa, result.root, ban.first, limits);
        if (ban.second) |byte| result.root = try strip(gpa, result.root, byte, limits);
    }
    const nodes = try gpa.dupe(*const m.Node, parsed.group_nodes);
    nodes[0] = result.root;
    collectCaptures(result.root, nodes);
    result.group_nodes = nodes;
    return result;
}
