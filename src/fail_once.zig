//! Test support for lish and the projects built on it: an allocator that fails exactly one
//! allocation, the way real memory pressure often does, so a test can check that a single failure
//! is reported. `std.testing.FailingAllocator` fails every allocation from its index on, which lets
//! a swallowed failure go unnoticed when the next allocation fails too.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const FailOnceAllocator = struct {
    child: Allocator,
    fail_index: usize,
    allocation_index: usize,
    /// Whether the allocation at `fail_index` happened; a sweep stops once it no longer does.
    failed: bool,

    pub fn init(child: Allocator, fail_index: usize) FailOnceAllocator {
        return .{ .child = child, .fail_index = fail_index, .allocation_index = 0, .failed = false };
    }

    pub fn allocator(self: *FailOnceAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn fromContext(context: *anyopaque) *FailOnceAllocator {
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, length: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self = fromContext(context);
        defer self.allocation_index += 1;
        if (self.allocation_index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.child.rawAlloc(length, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_length: usize, return_address: usize) bool {
        return fromContext(context).child.rawResize(memory, alignment, new_length, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_length: usize, return_address: usize) ?[*]u8 {
        return fromContext(context).child.rawRemap(memory, alignment, new_length, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        fromContext(context).child.rawFree(memory, alignment, return_address);
    }
};

test "only the chosen allocation fails; the ones before and after succeed" {
    var fail_once = FailOnceAllocator.init(std.testing.allocator, 1);
    const allocator = fail_once.allocator();

    const first = try allocator.alloc(u8, 4);
    defer allocator.free(first);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 4));
    const third = try allocator.alloc(u8, 4);
    defer allocator.free(third);
    try std.testing.expect(fail_once.failed);
}

test "a sweep past the last allocation sees nothing fail" {
    var fail_once = FailOnceAllocator.init(std.testing.allocator, 5);
    const memory = try fail_once.allocator().alloc(u8, 4);
    defer fail_once.allocator().free(memory);
    try std.testing.expect(!fail_once.failed);
}
