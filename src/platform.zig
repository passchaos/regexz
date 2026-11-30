//! Platform policy for allocator pools and program identities. WASM keeps the
//! complete regex engine while using its own allocator and single-thread model.
const std = @import("std");
const builtin = @import("builtin");
var next_atomic_id = std.atomic.Value(u64).init(1);
var next_single_threaded_id: u64 = 1;
pub fn nextProgramId() u64 {
    if (comptime builtin.single_threaded) {
        const value = next_single_threaded_id;
        next_single_threaded_id +%= 1;
        if (next_single_threaded_id == 0) next_single_threaded_id = 1;
        return value;
    }
    return next_atomic_id.fetchAdd(1, .monotonic);
}
pub fn allocatorPoolsSupported(allocator: std.mem.Allocator) bool {
    if (comptime builtin.cpu.arch.isWasm()) return false;
    if (allocator.vtable == std.heap.page_allocator.vtable) return true;
    if (comptime builtin.single_threaded) return false;
    return allocator.vtable == std.heap.smp_allocator.vtable;
}
pub fn yieldThread() void {
    if (comptime builtin.single_threaded) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
}
