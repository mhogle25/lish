const std = @import("std");
const exec_mod = @import("exec.zig");

const Allocator = std.mem.Allocator;
const Expression = exec_mod.Expression;
const Unit = exec_mod.Unit;
const Resolution = exec_mod.Resolution;

pub fn LruCache(comptime V: type) type {
    return struct {
        const Self = @This();

        const Node = struct {
            key: []const u8 = "",
            value: V = undefined,
            previous: ?usize = null,
            next: ?usize = null,
            active: bool = false,
        };

        nodes: []Node,
        map: std.StringHashMapUnmanaged(usize),
        head: ?usize = null,
        tail: ?usize = null,
        length: usize = 0,
        capacity: usize,
        allocator: Allocator,

        pub fn init(allocator: Allocator, capacity: usize) Allocator.Error!Self {
            const nodes = try allocator.alloc(Node, capacity);
            @memset(nodes, Node{});
            return .{
                .nodes = nodes,
                .map = .{},
                .capacity = capacity,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.nodes) |node| {
                if (node.active) {
                    self.allocator.free(node.key);
                }
            }
            self.map.deinit(self.allocator);
            self.allocator.free(self.nodes);
        }

        pub fn get(self: *Self, key: []const u8) ?V {
            const index = self.map.get(key) orelse return null;
            self.moveToFront(index);
            return self.nodes[index].value;
        }

        pub fn put(self: *Self, key: []const u8, value: V) Allocator.Error!void {
            if (self.capacity == 0) return;

            if (self.map.get(key)) |index| {
                self.nodes[index].value = value;
                self.moveToFront(index);
                return;
            }

            const index = if (self.length < self.capacity) self.takeFreeSlot() else self.evictOldest();

            const owned_key = try self.allocator.dupe(u8, key);
            self.nodes[index] = .{
                .key = owned_key,
                .value = value,
                .active = true,
            };
            try self.map.put(self.allocator, owned_key, index);
            self.addToFront(index);
        }

        fn takeFreeSlot(self: *Self) usize {
            const index = self.length;
            self.length += 1;
            return index;
        }

        fn evictOldest(self: *Self) usize {
            const oldest = self.tail orelse std.debug.panic("LruCache is full ({d} entries) but its list has no tail", .{self.length});
            _ = self.map.remove(self.nodes[oldest].key);
            self.allocator.free(self.nodes[oldest].key);
            self.removeFromList(oldest);
            self.nodes[oldest].active = false;
            return oldest;
        }

        pub fn clear(self: *Self) void {
            for (self.nodes[0..self.length]) |*node| {
                if (node.active) {
                    self.allocator.free(node.key);
                    node.* = .{};
                }
            }
            self.map.clearRetainingCapacity();
            self.head = null;
            self.tail = null;
            self.length = 0;
        }

        pub fn count(self: *const Self) usize {
            return self.map.count();
        }

        fn moveToFront(self: *Self, index: usize) void {
            if (self.head == index) return;
            self.removeFromList(index);
            self.addToFront(index);
        }

        fn addToFront(self: *Self, index: usize) void {
            self.nodes[index].previous = null;
            self.nodes[index].next = self.head;
            if (self.head) |old_head| {
                self.nodes[old_head].previous = index;
            }
            self.head = index;
            if (self.tail == null) {
                self.tail = index;
            }
        }

        fn removeFromList(self: *Self, index: usize) void {
            const node = self.nodes[index];
            if (node.previous) |previous| {
                self.nodes[previous].next = node.next;
            } else {
                self.head = node.next;
            }
            if (node.next) |next| {
                self.nodes[next].previous = node.previous;
            } else {
                self.tail = node.previous;
            }
        }
    };
}

/// Keyed by source; its units point into the parse allocator, which must outlive the cache.
pub const ExpressionCache = LruCache(Unit);

/// One slot array per unit, keyed by `unit_id`; an entry whose slots are live on the stack is pinned, and when every entry is pinned the new unit runs uncached.
pub const ResolutionCache = struct {
    const Node = struct {
        unit_id: u64 = 0,
        slots: []?Resolution = &.{},
        pins: u32 = 0,
        previous: ?usize = null,
        next: ?usize = null,
        active: bool = false,
    };

    nodes: []Node = &.{}, // allocated lazily on first use so init can't fail
    map: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    head: ?usize = null,
    tail: ?usize = null,
    length: usize = 0,
    capacity: usize,
    allocator: Allocator,

    pub fn init(allocator: Allocator, capacity: usize) ResolutionCache {
        return .{ .capacity = capacity, .allocator = allocator };
    }

    pub fn deinit(self: *ResolutionCache) void {
        for (self.nodes[0..self.length]) |node| {
            if (node.active) self.allocator.free(node.slots);
        }
        if (self.nodes.len > 0) self.allocator.free(self.nodes);
        self.map.deinit(self.allocator);
    }

    pub fn enter(self: *ResolutionCache, unit_id: u64, site_count: u32) Allocator.Error!?[]?Resolution {
        try self.ensureNodes();

        if (self.map.get(unit_id)) |index| {
            self.nodes[index].pins += 1;
            self.moveToFront(index);
            return self.nodes[index].slots;
        }

        try self.map.ensureUnusedCapacity(self.allocator, 1);
        const index = if (self.length < self.capacity) self.takeFreeSlot() else (self.evictVictim() orelse return null);

        const slots = try self.allocator.alloc(?Resolution, site_count);
        @memset(slots, null);
        self.nodes[index] = .{ .unit_id = unit_id, .slots = slots, .pins = 1, .active = true };
        self.map.putAssumeCapacity(unit_id, index);
        self.addToFront(index);
        return slots;
    }

    pub fn unpin(self: *ResolutionCache, unit_id: u64) void {
        if (self.map.get(unit_id)) |index| self.nodes[index].pins -= 1;
    }

    pub fn clear(self: *ResolutionCache) void {
        for (self.nodes[0..self.length]) |*node| {
            if (node.active) {
                self.allocator.free(node.slots);
                node.* = .{};
            }
        }
        self.map.clearRetainingCapacity();
        self.head = null;
        self.tail = null;
        self.length = 0;
    }

    pub fn count(self: *const ResolutionCache) usize {
        return self.map.count();
    }

    fn ensureNodes(self: *ResolutionCache) Allocator.Error!void {
        if (self.nodes.len == 0) {
            self.nodes = try self.allocator.alloc(Node, self.capacity);
            @memset(self.nodes, Node{});
        }
    }

    fn takeFreeSlot(self: *ResolutionCache) usize {
        const index = self.length;
        self.length += 1;
        return index;
    }

    fn evictVictim(self: *ResolutionCache) ?usize {
        var maybe = self.tail;
        while (maybe) |index| : (maybe = self.nodes[index].previous) {
            if (self.nodes[index].pins == 0) {
                _ = self.map.remove(self.nodes[index].unit_id);
                self.allocator.free(self.nodes[index].slots);
                self.removeFromList(index);
                self.nodes[index].active = false;
                return index;
            }
        }
        return null;
    }

    fn moveToFront(self: *ResolutionCache, index: usize) void {
        if (self.head == index) return;
        self.removeFromList(index);
        self.addToFront(index);
    }

    fn addToFront(self: *ResolutionCache, index: usize) void {
        self.nodes[index].previous = null;
        self.nodes[index].next = self.head;
        if (self.head) |old_head| self.nodes[old_head].previous = index;
        self.head = index;
        if (self.tail == null) self.tail = index;
    }

    fn removeFromList(self: *ResolutionCache, index: usize) void {
        const node = self.nodes[index];
        if (node.previous) |previous| self.nodes[previous].next = node.next else self.head = node.next;
        if (node.next) |next| self.nodes[next].previous = node.previous else self.tail = node.previous;
    }
};

const expr_parser = @import("parser.zig");
const validation_mod = @import("validation.zig");

fn parseAndValidate(allocator: Allocator, source: []const u8) !Unit {
    const ast_root = try expr_parser.parse(allocator, source);
    const result = try validation_mod.validate(allocator, ast_root);
    return switch (result) {
        .ok => |unit| unit,
        .err => error.TestUnexpectedResult,
    };
}

test "cache: basic put and get" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    const expression = try parseAndValidate(allocator, "+ 1 2");
    try cache.put("+ 1 2", expression);

    const cached = cache.get("+ 1 2");
    try std.testing.expect(cached != null);
    try std.testing.expectEqualStrings("+", cached.?.root.body.expression.name.body.value_literal.?.string);
}

test "cache: miss returns null" {
    var cache = try ExpressionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    try std.testing.expect(cache.get("nonexistent") == null);
}

test "cache: update existing key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    const first_expression = try parseAndValidate(allocator, "+ 1 2");
    const second_expression = try parseAndValidate(allocator, "* 3 4");

    try cache.put("key", first_expression);
    try cache.put("key", second_expression);

    try std.testing.expectEqual(@as(usize, 1), cache.count());

    const cached = cache.get("key").?;
    try std.testing.expectEqualStrings("*", cached.root.body.expression.name.body.value_literal.?.string);
}

test "cache: evicts least recently used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 3);
    defer cache.deinit();

    try cache.put("a", try parseAndValidate(allocator, "+ 1 2"));
    try cache.put("b", try parseAndValidate(allocator, "+ 3 4"));
    try cache.put("c", try parseAndValidate(allocator, "+ 5 6"));

    try cache.put("d", try parseAndValidate(allocator, "+ 7 8"));

    try std.testing.expect(cache.get("a") == null);
    try std.testing.expect(cache.get("b") != null);
    try std.testing.expect(cache.get("c") != null);
    try std.testing.expect(cache.get("d") != null);
}

test "cache: access refreshes LRU order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 3);
    defer cache.deinit();

    try cache.put("a", try parseAndValidate(allocator, "+ 1 2"));
    try cache.put("b", try parseAndValidate(allocator, "+ 3 4"));
    try cache.put("c", try parseAndValidate(allocator, "+ 5 6"));

    _ = cache.get("a");

    try cache.put("d", try parseAndValidate(allocator, "+ 7 8"));

    try std.testing.expect(cache.get("a") != null);
    try std.testing.expect(cache.get("b") == null);
    try std.testing.expect(cache.get("c") != null);
    try std.testing.expect(cache.get("d") != null);
}

test "cache: clear empties the cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    try cache.put("a", try parseAndValidate(allocator, "+ 1 2"));
    try cache.put("b", try parseAndValidate(allocator, "+ 3 4"));

    try std.testing.expectEqual(@as(usize, 2), cache.count());

    cache.clear();

    try std.testing.expectEqual(@as(usize, 0), cache.count());
    try std.testing.expect(cache.get("a") == null);
    try std.testing.expect(cache.get("b") == null);
}

test "cache: refill after clear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 2);
    defer cache.deinit();

    try cache.put("a", try parseAndValidate(allocator, "+ 1 2"));
    try cache.put("b", try parseAndValidate(allocator, "+ 3 4"));
    cache.clear();

    try cache.put("c", try parseAndValidate(allocator, "+ 5 6"));
    try cache.put("d", try parseAndValidate(allocator, "+ 7 8"));

    try std.testing.expectEqual(@as(usize, 2), cache.count());
    try std.testing.expect(cache.get("c") != null);
    try std.testing.expect(cache.get("d") != null);
}

test "cache: repeated evictions cycle correctly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 2);
    defer cache.deinit();

    const expression = try parseAndValidate(allocator, "+ 1 2");

    try cache.put("a", expression);
    try cache.put("b", expression);
    try cache.put("c", expression);
    try cache.put("d", expression);
    try cache.put("e", expression);

    try std.testing.expectEqual(@as(usize, 2), cache.count());
    try std.testing.expect(cache.get("a") == null);
    try std.testing.expect(cache.get("b") == null);
    try std.testing.expect(cache.get("c") == null);
    try std.testing.expect(cache.get("d") != null);
    try std.testing.expect(cache.get("e") != null);
}

test "cache: generic with simple values" {
    var cache = try LruCache(i32).init(std.testing.allocator, 3);
    defer cache.deinit();

    try cache.put("one", 1);
    try cache.put("two", 2);
    try cache.put("three", 3);

    try std.testing.expectEqual(@as(i32, 1), cache.get("one").?);
    try std.testing.expectEqual(@as(i32, 2), cache.get("two").?);
    try std.testing.expectEqual(@as(i32, 3), cache.get("three").?);

    try cache.put("four", 4);

    try std.testing.expect(cache.get("one") == null);
    try std.testing.expectEqual(@as(i32, 2), cache.get("two").?);
}

test "resolution cache: enter allocates slots not looked up yet, re-enter reuses them" {
    var cache = ResolutionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    const slots = (try cache.enter(1, 3)).?;
    try std.testing.expectEqual(@as(usize, 3), slots.len);
    try std.testing.expect(slots[0] == null);
    cache.unpin(1);

    const again = (try cache.enter(1, 3)).?;
    try std.testing.expectEqual(slots.ptr, again.ptr);
    cache.unpin(1);
}

test "resolution cache: ids that share their low 32 bits are different units" {
    var cache = ResolutionCache.init(std.testing.allocator, 4);
    defer cache.deinit();

    const low: u64 = 7;
    const high: u64 = low + (1 << 32);
    const low_slots = (try cache.enter(low, 2)).?;
    const high_slots = (try cache.enter(high, 3)).?;
    try std.testing.expect(low_slots.ptr != high_slots.ptr);
    try std.testing.expectEqual(@as(usize, 3), high_slots.len);
    cache.unpin(low);
    cache.unpin(high);
}

test "resolution cache: a pinned entry is never evicted" {
    var cache = ResolutionCache.init(std.testing.allocator, 2);
    defer cache.deinit();

    const first = (try cache.enter(1, 1)).?;
    _ = (try cache.enter(2, 1)).?;
    cache.unpin(2);

    _ = (try cache.enter(3, 1)).?;
    cache.unpin(3);
    cache.unpin(1);

    const again = (try cache.enter(1, 1)).?;
    try std.testing.expectEqual(first.ptr, again.ptr);
    cache.unpin(1);
}

test "cache: capacity 0 disables caching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var cache = try ExpressionCache.init(std.testing.allocator, 0);
    defer cache.deinit();

    const expression = try parseAndValidate(allocator, "+ 1 2");
    try cache.put("+ 1 2", expression);
    try cache.put("+ 1 2", expression);

    try std.testing.expect(cache.get("+ 1 2") == null);
    try std.testing.expectEqual(@as(usize, 0), cache.count());
}

test "resolution cache: capacity 0 runs every unit un-cached" {
    var cache = ResolutionCache.init(std.testing.allocator, 0);
    defer cache.deinit();

    try std.testing.expect((try cache.enter(1, 3)) == null);
    try std.testing.expect((try cache.enter(1, 3)) == null);
    try std.testing.expectEqual(@as(usize, 0), cache.count());
}

test "resolution cache: runs un-cached when every entry is pinned" {
    var cache = ResolutionCache.init(std.testing.allocator, 2);
    defer cache.deinit();

    _ = (try cache.enter(1, 1)).?;
    _ = (try cache.enter(2, 1)).?;
    try std.testing.expect((try cache.enter(3, 1)) == null);

    cache.unpin(1);
    cache.unpin(2);
}
