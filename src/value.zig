const std = @import("std");
const tok = @import("token.zig");

/// Nesting depth at which format stops descending and emits `[ ... ]`.
pub const MAX_DISPLAY_DEPTH: usize = 1000;

const TRUNCATED_LIST_SOURCE = std.fmt.comptimePrint("{c} ... {c}", .{ tok.LIST_OPEN, tok.LIST_CLOSE });

const LIST_ITEM_SEPARATOR = ' ';

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    float: f64,
    list: []const ?Value,

    pub fn asNumber(self: Value) ?Number {
        return switch (self) {
            .int => |int_value| .{ .int = int_value },
            .float => |float_value| .{ .float = float_value },
            .string, .list => null,
        };
    }

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |string| string,
            .int, .float, .list => null,
        };
    }

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int => |int| int,
            .float, .string, .list => null,
        };
    }

    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |float| float,
            .int, .string, .list => null,
        };
    }

    pub fn asList(self: Value) ?[]const ?Value {
        return switch (self) {
            .list => |items| items,
            .int, .float, .string => null,
        };
    }

    pub fn typeName(self: Value) []const u8 {
        return @tagName(self);
    }

    pub fn typeNameOptional(maybe: ?Value) []const u8 {
        return if (maybe) |value| value.typeName() else NONE_ID;
    }

    pub fn getI(self: Value) error{TypeMismatch}!i64 {
        return switch (self) {
            .int => |int_value| int_value,
            .float => |float_value| floatToInt(float_value),
            else => error.TypeMismatch,
        };
    }

    pub fn getF(self: Value) error{TypeMismatch}!f64 {
        return switch (self) {
            .float => |float_value| float_value,
            .int => |int_value| @floatFromInt(int_value),
            else => error.TypeMismatch,
        };
    }

    pub fn getS(self: Value, buffer: []u8) ![]const u8 {
        return switch (self) {
            .string => |text| text,
            .int => |int_value| try std.mem.print(buffer, "{d}", .{int_value}),
            .float => |float_value| try std.mem.print(buffer, "{f}", .{FloatText{ .number = float_value }}),
            .list => {
                var writer = std.Io.Writer.fixed(buffer);
                try self.format(&writer);
                return writer.buffered();
            },
        };
    }

    pub fn getL(self: Value) error{TypeMismatch}![]const ?Value {
        return switch (self) {
            .list => |items| items,
            else => error.TypeMismatch,
        };
    }

    pub fn sourceText(self: Value, allocator: std.mem.Allocator, max_length: ?usize) error{ OutOfMemory, StringTooLarge }![]const u8 {
        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();

        var mode = SourceTextMode.init(allocator, &out, max_length);
        defer mode.deinit();

        writeSource(SourceTextMode, &mode, self, &out.writer) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
            error.StringTooLarge => return error.StringTooLarge,
        };
        return out.toOwnedSlice();
    }

    pub fn eql(left: Value, right: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!bool {
        var current: ListPair = switch (shallowEql(left, right)) {
            .equal => return true,
            .not_equal => return false,
            .descend => |pair| pair,
        };

        var pending = std.ArrayList(ListPair).empty;
        defer pending.deinit(allocator);

        while (true) {
            for (current.left, current.right) |left_item, right_item| {
                const left_inner = left_item orelse {
                    if (right_item != null) return false;
                    continue;
                };
                const right_inner = right_item orelse return false;

                switch (shallowEql(left_inner, right_inner)) {
                    .equal => {},
                    .not_equal => return false,
                    .descend => |pair| try pending.append(allocator, pair),
                }
            }

            current = pending.pop() orelse return true;
        }
    }

    pub fn dupe(self: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
        switch (self) {
            .int, .float => return self,
            .string => |text| return .{ .string = try allocator.dupe(u8, text) },
            .list => {},
        }

        var pending = std.ArrayList(CopyTask).empty;
        defer pending.deinit(allocator);

        const root = try allocator.alloc(?Value, self.list.len);
        var current: CopyTask = .{ .source = self.list, .destination = root };
        while (true) {
            for (current.source, current.destination) |item, *slot| {
                const inner = item orelse {
                    slot.* = null;
                    continue;
                };

                switch (inner) {
                    .int, .float => slot.* = inner,
                    .string => |text| slot.* = .{ .string = try allocator.dupe(u8, text) },
                    .list => |items| {
                        const copy = try allocator.alloc(?Value, items.len);
                        slot.* = .{ .list = copy };
                        try pending.append(allocator, .{ .source = items, .destination = copy });
                    },
                }
            }

            current = pending.pop() orelse break;
        }

        return .{ .list = root };
    }

    pub fn format(self: Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var mode = FormatMode.init();
        return writeSource(FormatMode, &mode, self, writer);
    }
};

pub fn optionalEql(maybe_left: ?Value, maybe_right: ?Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!bool {
    const left = maybe_left orelse return maybe_right == null;
    const right = maybe_right orelse return false;
    return left.eql(right, allocator);
}

pub const Number = union(enum) {
    int: i64,
    float: f64,

    pub fn toFloat(self: Number) f64 {
        return switch (self) {
            .int => |int_value| @floatFromInt(int_value),
            .float => |float_value| float_value,
        };
    }

    pub fn toValue(self: Number) Value {
        return switch (self) {
            .int => |int_value| .{ .int = int_value },
            .float => |float_value| .{ .float = float_value },
        };
    }

    pub fn pair(left: Number, right: Number) NumberPair {
        return switch (left) {
            .int => |left_int| switch (right) {
                .int => |right_int| .{ .ints = .{ .left = left_int, .right = right_int } },
                .float => |right_float| .{ .floats = .{ .left = @floatFromInt(left_int), .right = right_float } },
            },
            .float => |left_float| .{ .floats = .{ .left = left_float, .right = right.toFloat() } },
        };
    }

    pub fn pairValues(left: Value, right: Value) ?NumberPair {
        const left_number = left.asNumber() orelse return null;
        const right_number = right.asNumber() orelse return null;
        return pair(left_number, right_number);
    }
};

pub const NumberPair = union(enum) {
    ints: struct { left: i64, right: i64 },
    floats: struct { left: f64, right: f64 },

    /// A total order: NaN comes after every other number, and two NaNs are equal.
    pub fn order(self: NumberPair) std.math.Order {
        return switch (self) {
            .ints => |both| std.math.order(both.left, both.right),
            .floats => |both| orderFloats(both.left, both.right),
        };
    }

    /// Whether `order` is `.lt`. Branches only on NaN, which real data almost never has.
    pub fn lessThan(self: NumberPair) bool {
        return switch (self) {
            .ints => |both| both.left < both.right,
            .floats => |both| if (std.math.isNan(both.left) or std.math.isNan(both.right)) !std.math.isNan(both.left) else both.left < both.right,
        };
    }
};

fn orderFloats(left: f64, right: f64) std.math.Order {
    const left_is_nan = std.math.isNan(left);
    const right_is_nan = std.math.isNan(right);
    if (left_is_nan or right_is_nan) return std.math.order(@intFromBool(left_is_nan), @intFromBool(right_is_nan));
    return std.math.order(left, right);
}

fn writeSource(comptime Mode: type, mode: *Mode, value: Value, writer: *std.Io.Writer) Mode.Error!void {
    try writeValue(Mode, mode, value, writer);
    try mode.checkLength();

    while (mode.top()) |frame| {
        if (frame.index == frame.items.len) {
            try writer.writeByte(tok.LIST_CLOSE);
            mode.pop();
            try mode.checkLength();
            continue;
        }

        if (frame.index > 0) try writer.writeByte(LIST_ITEM_SEPARATOR);
        const item = frame.items[frame.index];
        frame.index += 1;

        if (item) |inner| {
            try writeValue(Mode, mode, inner, writer);
        } else {
            try writer.writeAll(NONE_SOURCE);
        }
        try mode.checkLength();
    }
}

fn writeValue(comptime Mode: type, mode: *Mode, value: Value, writer: *std.Io.Writer) Mode.Error!void {
    switch (value) {
        .string => |text| try writeQuotedString(writer, text),
        .int => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{f}", .{FloatText{ .number = number }}),
        .list => |items| {
            if (!try mode.enter(items)) return writer.writeAll(TRUNCATED_LIST_SOURCE);
            try writer.writeByte(tok.LIST_OPEN);
        },
    }
}

/// A float as lish shows it, as source and as text (`{f}`): a whole one keeps its `.0`, or it would read as an int.
pub const FloatText = struct {
    number: f64,

    pub fn format(self: FloatText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}", .{self.number});
        if (std.math.isFinite(self.number) and @trunc(self.number) == self.number) try writer.print("{c}0", .{tok.DECIMAL_POINT});
    }
};

fn writeQuotedString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte(tok.QUOTE_DOUBLE);
    for (text) |character| {
        switch (character) {
            tok.QUOTE_DOUBLE => try writer.writeAll("\\\""),
            tok.BACKSLASH => try writer.writeAll("\\\\"),
            tok.NEWLINE => try writer.writeAll("\\n"),
            tok.CARRIAGE_RETURN => try writer.writeAll("\\r"),
            tok.TAB => try writer.writeAll("\\t"),
            else => try writer.writeByte(character),
        }
    }
    try writer.writeByte(tok.QUOTE_DOUBLE);
}

const SourceFrame = struct {
    items: []const ?Value,
    index: usize = 0,
};

const FormatMode = struct {
    const Error = std.Io.Writer.Error;

    frames: [MAX_DISPLAY_DEPTH]SourceFrame = undefined,
    length: usize = 0,

    fn init() FormatMode {
        return .{};
    }

    fn enter(self: *FormatMode, items: []const ?Value) Error!bool {
        if (self.length == self.frames.len) return false;
        self.frames[self.length] = .{ .items = items };
        self.length += 1;
        return true;
    }

    fn top(self: *FormatMode) ?*SourceFrame {
        if (self.length == 0) return null;
        return &self.frames[self.length - 1];
    }

    fn pop(self: *FormatMode) void {
        self.length -= 1;
    }

    fn checkLength(_: *FormatMode) Error!void {}
};

const SourceTextMode = struct {
    const Error = std.Io.Writer.Error || error{ OutOfMemory, StringTooLarge };

    frames: std.ArrayList(SourceFrame) = .empty,
    allocator: std.mem.Allocator,
    out: *std.Io.Writer.Allocating,
    max_length: ?usize,

    fn init(allocator: std.mem.Allocator, out: *std.Io.Writer.Allocating, max_length: ?usize) SourceTextMode {
        return .{ .allocator = allocator, .out = out, .max_length = max_length };
    }

    fn deinit(self: *SourceTextMode) void {
        self.frames.deinit(self.allocator);
    }

    fn enter(self: *SourceTextMode, items: []const ?Value) Error!bool {
        try self.frames.append(self.allocator, .{ .items = items });
        return true;
    }

    fn top(self: *SourceTextMode) ?*SourceFrame {
        if (self.frames.items.len == 0) return null;
        return &self.frames.items[self.frames.items.len - 1];
    }

    fn pop(self: *SourceTextMode) void {
        self.frames.shrinkRetainingCapacity(self.frames.items.len - 1);
    }

    fn checkLength(self: *SourceTextMode) Error!void {
        const limit = self.max_length orelse return;
        if (self.out.written().len > limit) return error.StringTooLarge;
    }
};

/// One shallow eql step: scalars settle; equal-length lists need their elements walked.
const ShallowEql = union(enum) {
    equal,
    not_equal,
    descend: ListPair,
};

fn shallowEql(left: Value, right: Value) ShallowEql {
    switch (left) {
        .string => |left_string| {
            const right_string = right.asString() orelse return .not_equal;
            return if (std.mem.eql(u8, left_string, right_string)) .equal else .not_equal;
        },
        .int => |left_int| {
            const right_int = right.asInt() orelse return .not_equal;
            return if (left_int == right_int) .equal else .not_equal;
        },
        .float => |left_float| {
            const right_float = right.asFloat() orelse return .not_equal;
            return if (left_float == right_float) .equal else .not_equal;
        },
        .list => |left_list| {
            const right_list = right.asList() orelse return .not_equal;
            return if (left_list.len == right_list.len) .{ .descend = .{ .left = left_list, .right = right_list } } else .not_equal;
        },
    }
}

const ListPair = struct {
    left: []const ?Value,
    right: []const ?Value,
};

const CopyTask = struct {
    source: []const ?Value,
    destination: []?Value,
};

/// The string identifier for the null/absent value in lish.
pub const NONE_ID = "none";

/// Source spelling of the absent value (`$none`).
pub const NONE_SOURCE = std.fmt.comptimePrint("{c}{s}", .{ tok.EXPRESSION_SINGLE, NONE_ID });

/// Truthy/falsy convention: "some" is truthy, null is falsy.
pub const SOME: Value = .{ .string = "some" };
pub const NONE: ?Value = null;

pub fn some() ?Value {
    return SOME;
}

pub fn toCondition(condition: bool) ?Value {
    return if (condition) some() else NONE;
}

pub fn floatToInt(float_value: f64) i64 {
    if (std.math.isNan(float_value)) return 0;

    const max_f: f64 = @floatFromInt(std.math.maxInt(i64));
    const min_f: f64 = @floatFromInt(std.math.minInt(i64));
    if (float_value >= max_f) return std.math.maxInt(i64);
    if (float_value <= min_f) return std.math.minInt(i64);

    return @trunc(float_value);
}

/// How a `Signature` describes its types, for people and tooling; nothing enforces it, and `render` is the one place each form is spelled.
pub const LishType = union(enum) {
    string,
    int,
    float,
    list,
    none,
    /// One exact value, such as `"ortho"`, `2` or `[0 0]`.
    literal: Value,
    // TODO: element/tuple shapes (`list of int`, `[int, string]`) when an op needs them
    /// Any of these; may mix types and literals (`string|"ortho"`).
    one_of: OneOf,

    /// A named union renders as its name; an unnamed one as its members.
    pub const OneOf = struct {
        name: ?[]const u8 = null,
        members: []const LishType,
    };

    /// Any value: every kind, but not none.
    pub const any: LishType = .{ .one_of = .{ .name = "any", .members = &.{ .string, .int, .float, .list } } };
    pub const number: LishType = .{ .one_of = .{ .name = "number", .members = &.{ .int, .float } } };
    /// Anything an op can walk.
    pub const collection: LishType = .{ .one_of = .{ .name = "collection", .members = &.{ .string, .list } } };
    /// The string "some", which a comparison returns when it holds.
    pub const some: LishType = .{ .literal = SOME };

    pub fn oneOf(comptime types: []const LishType, comptime literals: []const []const u8) LishType {
        return .{ .one_of = .{ .members = comptime oneOfMembers(types, literals) } };
    }

    /// Whether every value this type accepts, `other` accepts too: `int` fits `number`, `2` fits `int`.
    /// Unions compare by their members, in any order and at any depth; names are only for display.
    /// Literals compare as `is` does (`2` isn't `2.0`), which needs `allocator` for nested lists.
    pub fn fits(self: LishType, other: LishType, allocator: std.mem.Allocator) std.mem.Allocator.Error!bool {
        switch (self) {
            .one_of => |union_type| {
                for (union_type.members) |member| {
                    if (!try member.fits(other, allocator)) return false;
                }
                return true;
            },
            else => return other.includes(self, allocator),
        }
    }

    /// Whether the two types accept exactly the same values.
    pub fn sameAs(self: LishType, other: LishType, allocator: std.mem.Allocator) std.mem.Allocator.Error!bool {
        return try self.fits(other, allocator) and try other.fits(self, allocator);
    }

    fn includes(self: LishType, single: LishType, allocator: std.mem.Allocator) std.mem.Allocator.Error!bool {
        switch (self) {
            .one_of => |union_type| {
                for (union_type.members) |member| {
                    if (try member.includes(single, allocator)) return true;
                }
                return false;
            },
            .literal => |value| return switch (single) {
                .literal => |single_value| value.eql(single_value, allocator),
                else => false,
            },
            else => {
                const single_kind = switch (single) {
                    .literal => |value| kindOf(value),
                    else => single,
                };
                return std.meta.activeTag(self) == std.meta.activeTag(single_kind);
            },
        }
    }

    pub fn render(self: LishType, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .none => try writer.writeAll("$none"),
            .literal => |value| try value.format(writer),
            .one_of => |union_type| try renderUnion(union_type, writer),
            else => try writer.writeAll(@tagName(self)),
        }
    }
};

fn kindOf(value: Value) LishType {
    return switch (value) {
        .string => .string,
        .int => .int,
        .float => .float,
        .list => .list,
    };
}

fn renderUnion(union_type: LishType.OneOf, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (union_type.name) |name| return writer.writeAll(name);

    for (union_type.members, 0..) |member, i| {
        if (i > 0) try writer.writeByte('|');
        try member.render(writer);
    }
}

fn oneOfMembers(comptime types: []const LishType, comptime literals: []const []const u8) []const LishType {
    var members: [types.len + literals.len]LishType = undefined;
    for (types, 0..) |member_type, index| members[index] = member_type;
    for (literals, 0..) |literal, index| members[types.len + index] = .{ .literal = .{ .string = literal } };
    const frozen = members;
    return &frozen;
}

fn expectRendered(expected: []const u8, lish_type: LishType) !void {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try lish_type.render(&writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "LishType.render spells a union mixing generic types and quoted literals" {
    try expectRendered("number|\"slow\"|\"fast\"|$none", .{ .one_of = .{ .members = &.{ .number, .{ .literal = .{ .string = "slow" } }, .{ .literal = .{ .string = "fast" } }, .none } } });
}

test "LishType.oneOf adds a literal member for each string" {
    try expectRendered("number|\"slow\"|\"fast\"", LishType.oneOf(&.{.number}, &.{ "slow", "fast" }));
}

test "LishType: number and collection are named unions, rendered by name" {
    try std.testing.expectEqualStrings("number", LishType.number.one_of.name.?);
    try std.testing.expectEqualSlices(LishType, &.{ .int, .float }, LishType.number.one_of.members);
    try std.testing.expectEqualStrings("collection", LishType.collection.one_of.name.?);
    try std.testing.expectEqualSlices(LishType, &.{ .string, .list }, LishType.collection.one_of.members);

    try expectRendered("number", .number);
    try expectRendered("collection", .collection);
}

fn expectFits(expected: bool, self: LishType, other: LishType) !void {
    try std.testing.expectEqual(expected, try self.fits(other, std.testing.allocator));
}

fn expectSame(expected: bool, self: LishType, other: LishType) !void {
    try std.testing.expectEqual(expected, try self.sameAs(other, std.testing.allocator));
    try std.testing.expectEqual(expected, try other.sameAs(self, std.testing.allocator));
}

const int_or_float: LishType = .{ .one_of = .{ .members = &.{ .int, .float } } };
const float_int_float: LishType = .{ .one_of = .{ .members = &.{ .float, .int, .float } } };
const every_kind: LishType = .{ .one_of = .{ .members = &.{ .list, .float, .string, .int } } };
const any_or_none: LishType = .{ .one_of = .{ .members = &.{ .any, .none } } };
const slow: LishType = .{ .literal = .{ .string = "slow" } };
const literal_two: LishType = .{ .literal = .{ .int = 2 } };
const literal_two_point_zero: LishType = .{ .literal = .{ .float = 2.0 } };
const literal_zero_zero: LishType = .{ .literal = .{ .list = &.{ .{ .int = 0 }, .{ .int = 0 } } } };

test "LishType.fits: a type fits a union holding it, not the other way round" {
    try expectFits(true, .int, .number);
    try expectFits(true, .float, .number);
    try expectFits(true, .number, .number);
    try expectFits(false, .number, .int);
    try expectFits(false, .string, .number);
    try expectFits(true, .number, .any);
    try expectFits(false, .any, .number);
}

test "LishType.fits: a literal fits its kind and itself, a kind doesn't fit a literal" {
    try expectFits(true, slow, .string);
    try expectFits(true, slow, slow);
    try expectFits(false, slow, .{ .literal = .{ .string = "fast" } });
    try expectFits(false, .string, slow);
    try expectFits(true, slow, LishType.oneOf(&.{.int}, &.{ "fast", "slow" }));
    try expectFits(false, slow, .number);
}

test "LishType.sameAs: unions match by members, whatever their order, repeats, nesting or names" {
    try expectSame(true, .number, int_or_float);
    try expectSame(true, .number, float_int_float);
    try expectSame(true, .{ .one_of = .{ .members = &.{ .number, .string } } }, .{ .one_of = .{ .members = &.{ .string, .float, .int } } });
    try expectSame(true, .any, every_kind);
    try expectSame(false, .number, .int);
    try expectSame(false, .collection, .any);
}

test "LishType: any holds every kind of value but not none" {
    try expectFits(false, .none, .any);
    try expectFits(true, .any, any_or_none);
    try expectSame(false, .any, any_or_none);
    try expectFits(true, slow, .any);
}

fn literalUnion(comptime values: []const Value) LishType {
    comptime var members: [values.len]LishType = undefined;
    inline for (values, 0..) |value, index| members[index] = .{ .literal = value };
    const frozen = members;
    return .{ .one_of = .{ .members = &frozen } };
}

test "LishType: some is the literal string some, so it fits string and any" {
    try std.testing.expectEqualStrings("some", LishType.some.literal.string);
    try expectRendered("\"some\"", .some);
    try expectFits(true, .some, .string);
    try expectFits(true, .some, .any);
    try expectFits(false, .some, .number);
    try expectSame(true, .some, .{ .literal = .{ .string = "some" } });
}

test "LishType: a literal can be any value, and renders as lish source" {
    try expectRendered("2", literal_two);
    try expectRendered("2.0", literal_two_point_zero);
    try expectRendered("[0 0]", literal_zero_zero);
    try expectRendered("\"slow\"", slow);
    try expectRendered("0|1|2", comptime literalUnion(&.{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } }));
}

test "LishType.fits: a number or list literal fits its kind, and 2 isn't 2.0" {
    try expectFits(true, literal_two, .int);
    try expectFits(true, literal_two, .number);
    try expectFits(false, literal_two, .float);
    try expectFits(true, literal_two_point_zero, .float);
    try expectFits(false, literal_two_point_zero, .int);
    try expectFits(true, literal_zero_zero, .list);
    try expectFits(true, literal_zero_zero, .any);
    try expectFits(false, literal_zero_zero, .string);
    try expectSame(false, literal_two, literal_two_point_zero);
}

test "LishType.fits: a literal fits only an equal literal" {
    const zero_one_two = comptime literalUnion(&.{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } });
    try expectFits(false, literal_two, .{ .literal = .{ .int = 3 } });
    try expectFits(true, literal_two, zero_one_two);
    try expectFits(false, .{ .literal = .{ .int = 3 } }, zero_one_two);
    try expectFits(false, literal_two_point_zero, zero_one_two);
}

test "LishType.sameAs: literals compare as is does, lists item by item at any depth" {
    try expectSame(true, comptime literalUnion(&.{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } }), comptime literalUnion(&.{ .{ .int = 2 }, .{ .int = 1 }, .{ .int = 0 } }));
    try expectSame(true, literal_zero_zero, .{ .literal = .{ .list = &.{ .{ .int = 0 }, .{ .int = 0 } } } });
    try expectSame(false, literal_zero_zero, .{ .literal = .{ .list = &.{ .{ .int = 0 }, .{ .float = 0.0 } } } });

    const nested: LishType = .{ .literal = .{ .list = &.{ .{ .list = &.{ .{ .int = 1 }, null } }, .{ .int = 2 } } } };
    try expectSame(true, nested, .{ .literal = .{ .list = &.{ .{ .list = &.{ .{ .int = 1 }, null } }, .{ .int = 2 } } } });
    try expectSame(false, nested, .{ .literal = .{ .list = &.{ .{ .list = &.{ .{ .int = 1 }, .{ .int = 3 } } }, .{ .int = 2 } } } });
}

test "LishType: an unnamed union renders its members, and a named member by its name" {
    try expectRendered("int|float", .{ .one_of = .{ .members = &.{ .int, .float } } });
    try expectRendered("number|string", .{ .one_of = .{ .members = &.{ .number, .string } } });
}

test "value int" {
    const value: Value = .{ .int = 42 };
    try std.testing.expectEqual(@as(i64, 42), try value.getI());
    try std.testing.expectEqual(@as(f64, 42.0), try value.getF());
}

test "value float" {
    const value: Value = .{ .float = 3.14 };
    try std.testing.expectEqual(@as(f64, 3.14), try value.getF());
    try std.testing.expectEqual(@as(i64, 3), try value.getI());
}

test "value: getS keeps a whole float's .0" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2.0", try (Value{ .float = 2.0 }).getS(&buffer));
    try std.testing.expectEqualStrings("2.5", try (Value{ .float = 2.5 }).getS(&buffer));
    try std.testing.expectEqualStrings("2", try (Value{ .int = 2 }).getS(&buffer));
}

test "value string" {
    const value: Value = .{ .string = "hello" };
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try value.getS(&buffer));
    try std.testing.expectError(error.TypeMismatch, value.getI());
}

test "value list" {
    const items = [_]?Value{
        .{ .int = 1 },
        .{ .int = 2 },
        null,
    };
    const value: Value = .{ .list = &items };
    const list = try value.getL();
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqual(@as(i64, 1), list[0].?.int);
    try std.testing.expectEqual(@as(i64, 2), list[1].?.int);
    try std.testing.expect(list[2] == null);
}

test "value equality" {
    const first: Value = .{ .int = 5 };
    const same: Value = .{ .int = 5 };
    const different: Value = .{ .int = 6 };
    const different_type: Value = .{ .string = "5" };

    try std.testing.expect(try first.eql(same, std.testing.allocator));
    try std.testing.expect(!(try first.eql(different, std.testing.allocator)));
    try std.testing.expect(!(try first.eql(different_type, std.testing.allocator)));
}

test "condition" {
    try std.testing.expect(toCondition(true) != null);
    try std.testing.expect(toCondition(false) == null);
}

test "floatToInt saturates and never traps on non-finite or out-of-range input" {
    try std.testing.expectEqual(@as(i64, 3), floatToInt(3.7));
    try std.testing.expectEqual(@as(i64, -3), floatToInt(-3.7));
    try std.testing.expectEqual(std.math.maxInt(i64), floatToInt(std.math.inf(f64)));
    try std.testing.expectEqual(std.math.minInt(i64), floatToInt(-std.math.inf(f64)));
    try std.testing.expectEqual(std.math.maxInt(i64), floatToInt(1e300));
    try std.testing.expectEqual(std.math.minInt(i64), floatToInt(-1e300));
    try std.testing.expectEqual(@as(i64, 0), floatToInt(std.math.nan(f64)));
}

test "value: asNumber accepts only ints and floats, and toValue gives the same value back" {
    const items = [_]?Value{.{ .int = 1 }};
    try std.testing.expectEqual(Number{ .int = 7 }, (Value{ .int = 7 }).asNumber().?);
    try std.testing.expectEqual(Number{ .float = 2.5 }, (Value{ .float = 2.5 }).asNumber().?);
    try std.testing.expect((Value{ .string = "7" }).asNumber() == null);
    try std.testing.expect((Value{ .list = &items }).asNumber() == null);

    try std.testing.expectEqual(Value{ .int = 7 }, (Number{ .int = 7 }).toValue());
    try std.testing.expectEqual(Value{ .float = 2.5 }, (Number{ .float = 2.5 }).toValue());
}

test "value: each accessor gives its own kind's contents and null for every other kind" {
    const items = [_]?Value{.{ .int = 1 }};
    const kinds = [_]Value{ .{ .int = 7 }, .{ .float = 2.5 }, .{ .string = "seven" }, .{ .list = &items } };

    for (kinds, 0..) |value, kind| {
        try std.testing.expectEqual(kind == 0, value.asInt() != null);
        try std.testing.expectEqual(kind == 1, value.asFloat() != null);
        try std.testing.expectEqual(kind == 2, value.asString() != null);
        try std.testing.expectEqual(kind == 3, value.asList() != null);
    }
    try std.testing.expectEqual(@as(i64, 7), kinds[0].asInt().?);
    try std.testing.expectEqual(@as(f64, 2.5), kinds[1].asFloat().?);
    try std.testing.expectEqualStrings("seven", kinds[2].asString().?);
    try std.testing.expectEqual(@as(usize, 1), kinds[3].asList().?.len);
}

test "value: eql tells values of the same kind apart by their contents" {
    const allocator = std.testing.allocator;
    const one_two = [_]?Value{ .{ .int = 1 }, .{ .int = 2 } };
    const one_two_again = [_]?Value{ .{ .int = 1 }, .{ .int = 2 } };
    const one_three = [_]?Value{ .{ .int = 1 }, .{ .int = 3 } };
    const one_two_three = [_]?Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const list: Value = .{ .list = &one_two };

    try std.testing.expect(try (Value{ .float = 1.5 }).eql(.{ .float = 1.5 }, allocator));
    try std.testing.expect(!(try (Value{ .float = 1.5 }).eql(.{ .float = 2.5 }, allocator)));
    try std.testing.expect(try (Value{ .string = "a" }).eql(.{ .string = "a" }, allocator));
    try std.testing.expect(!(try (Value{ .string = "a" }).eql(.{ .string = "b" }, allocator)));
    try std.testing.expect(try list.eql(.{ .list = &one_two_again }, allocator));
    try std.testing.expect(!(try list.eql(.{ .list = &one_three }, allocator)));
    try std.testing.expect(!(try list.eql(.{ .list = &one_two_three }, allocator)));
    try std.testing.expect(!(try (Value{ .list = &one_two_three }).eql(list, allocator)));
}

test "value: an int never equals the float with the same value" {
    const int: Value = .{ .int = 1 };
    const float: Value = .{ .float = 1.0 };
    try std.testing.expect(!(try int.eql(float, std.testing.allocator)));
    try std.testing.expect(!(try float.eql(int, std.testing.allocator)));
}

test "value: NumberPair.order is a total order, with NaN after every other number" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    try std.testing.expectEqual(std.math.Order.gt, Number.pair(.{ .float = nan }, .{ .float = inf }).order());
    try std.testing.expectEqual(std.math.Order.lt, Number.pair(.{ .float = -inf }, .{ .float = nan }).order());
    try std.testing.expectEqual(std.math.Order.eq, Number.pair(.{ .float = nan }, .{ .float = nan }).order());
    try std.testing.expectEqual(std.math.Order.gt, Number.pair(.{ .float = nan }, .{ .int = 5 }).order());
    try std.testing.expectEqual(std.math.Order.lt, Number.pair(.{ .int = 5 }, .{ .float = nan }).order());
    try std.testing.expectEqual(std.math.Order.lt, Number.pair(.{ .int = 9007199254740992 }, .{ .int = 9007199254740993 }).order());
    try std.testing.expectEqual(std.math.Order.eq, Number.pair(.{ .float = -0.0 }, .{ .float = 0.0 }).order());
}

test "value: NumberPair.lessThan always agrees with order" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const numbers = [_]Number{ .{ .float = nan }, .{ .float = -inf }, .{ .float = -1.5 }, .{ .float = -0.0 }, .{ .float = 0.0 }, .{ .int = 0 }, .{ .int = 1 }, .{ .float = 2.5 }, .{ .int = 3 }, .{ .float = inf } };
    for (numbers) |left| {
        for (numbers) |right| {
            const both = Number.pair(left, right);
            try std.testing.expectEqual(both.order() == .lt, both.lessThan());
        }
    }
}

test "value: Number.pair keeps two ints as ints and makes both floats when either is a float" {
    const one: Number = .{ .int = 1 };
    const two: Number = .{ .int = 2 };
    const one_and_a_half: Number = .{ .float = 1.5 };
    const two_and_a_half: Number = .{ .float = 2.5 };

    try std.testing.expectEqual(NumberPair{ .ints = .{ .left = 1, .right = 2 } }, Number.pair(one, two));
    try std.testing.expectEqual(NumberPair{ .floats = .{ .left = 1.0, .right = 2.5 } }, Number.pair(one, two_and_a_half));
    try std.testing.expectEqual(NumberPair{ .floats = .{ .left = 1.5, .right = 2.0 } }, Number.pair(one_and_a_half, two));
    try std.testing.expectEqual(NumberPair{ .floats = .{ .left = 1.5, .right = 2.5 } }, Number.pair(one_and_a_half, two_and_a_half));
}

test "value: Number.pair keeps ints past 2^53 exact, where floats would make them equal" {
    const larger: Number = .{ .int = 9007199254740993 };
    const smaller: Number = .{ .int = 9007199254740992 };
    try std.testing.expectEqual(larger.toFloat(), smaller.toFloat());
    try std.testing.expectEqual(NumberPair{ .ints = .{ .left = 9007199254740993, .right = 9007199254740992 } }, Number.pair(larger, smaller));
}

test "value: Number.pairValues pairs two numbers and gives nothing when either is not a number" {
    const one: Value = .{ .int = 1 };
    const two_and_a_half: Value = .{ .float = 2.5 };
    const word: Value = .{ .string = "2" };

    try std.testing.expectEqual(NumberPair{ .floats = .{ .left = 1.0, .right = 2.5 } }, Number.pairValues(one, two_and_a_half).?);
    try std.testing.expect(Number.pairValues(one, word) == null);
    try std.testing.expect(Number.pairValues(word, one) == null);
}

test "value dupe survives its source arena" {
    var source = std.heap.ArenaAllocator.init(std.testing.allocator);
    const scratch = source.allocator();

    const inner = try scratch.alloc(?Value, 2);
    inner[0] = .{ .string = try scratch.dupe(u8, "hi") };
    inner[1] = null;
    const original: Value = .{ .list = &[_]?Value{
        .{ .string = try scratch.dupe(u8, "keep me") },
        .{ .int = 7 },
        .{ .list = inner },
    } };

    const kept = try original.dupe(std.testing.allocator);
    defer freeValue(std.testing.allocator, kept);

    source.deinit();

    const items = try kept.getL();
    try std.testing.expectEqualStrings("keep me", items[0].?.string);
    try std.testing.expectEqual(@as(i64, 7), items[1].?.int);
    const nested = try items[2].?.getL();
    try std.testing.expectEqualStrings("hi", nested[0].?.string);
    try std.testing.expect(nested[1] == null);
}

fn freeValue(allocator: std.mem.Allocator, value: Value) void {
    switch (value) {
        .string => |text| allocator.free(text),
        .list => |items| {
            for (items) |item| if (item) |inner| freeValue(allocator, inner);
            allocator.free(items);
        },
        .int, .float => {},
    }
}

test "value: eql and dupe handle deep nesting without native recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const depth = 100_000;
    var left: Value = .{ .int = 7 };
    var right: Value = .{ .int = 7 };
    var other: Value = .{ .int = 8 };
    for (0..depth) |_| {
        left = try wrapInList(allocator, left);
        right = try wrapInList(allocator, right);
        other = try wrapInList(allocator, other);
    }

    try std.testing.expect(try left.eql(right, allocator));
    try std.testing.expect(!(try left.eql(other, allocator)));

    const copy = try left.dupe(allocator);
    try std.testing.expect(try left.eql(copy, allocator));
}

test "value: format truncates lists past MAX_DISPLAY_DEPTH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var shallow: Value = .{ .int = 7 };
    for (0..MAX_DISPLAY_DEPTH - 1) |_| shallow = try wrapInList(allocator, shallow);

    var deep: Value = .{ .int = 7 };
    for (0..MAX_DISPLAY_DEPTH + 5) |_| deep = try wrapInList(allocator, deep);

    var shallow_buffer: [8 * 1024]u8 = undefined;
    var shallow_writer = std.Io.Writer.fixed(&shallow_buffer);
    try shallow.format(&shallow_writer);
    try std.testing.expect(std.mem.find(u8, shallow_writer.buffered(), "7") != null);
    try std.testing.expect(std.mem.find(u8, shallow_writer.buffered(), "[ ... ]") == null);

    var deep_buffer: [8 * 1024]u8 = undefined;
    var deep_writer = std.Io.Writer.fixed(&deep_buffer);
    try deep.format(&deep_writer);
    try std.testing.expect(std.mem.find(u8, deep_writer.buffered(), "[ ... ]") != null);
    try std.testing.expect(std.mem.find(u8, deep_writer.buffered(), "7") == null);
}

fn wrapInList(allocator: std.mem.Allocator, value: Value) !Value {
    const items = try allocator.alloc(?Value, 1);
    items[0] = value;
    return .{ .list = items };
}

test "value: format renders source style with quoting and $none" {
    const items = [_]?Value{ .{ .int = 1 }, .{ .string = "a b" }, null };
    const value: Value = .{ .list = &items };

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try value.format(&writer);
    try std.testing.expectEqualStrings("[1 \"a b\" $none]", writer.buffered());

    var string_buffer: [64]u8 = undefined;
    var string_writer = std.Io.Writer.fixed(&string_buffer);
    try (Value{ .string = "quote \" and \\ and\n" }).format(&string_writer);
    try std.testing.expectEqualStrings("\"quote \\\" and \\\\ and\\n\"", string_writer.buffered());
}

test "value: sourceText matches format and is depth-unbounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const items = [_]?Value{ .{ .int = 1 }, .{ .string = "a" }, null };
    const small: Value = .{ .list = &items };
    try std.testing.expectEqualStrings("[1 \"a\" $none]", try small.sourceText(allocator, null));

    var deep: Value = .{ .int = 7 };
    for (0..100_000) |_| deep = try wrapInList(allocator, deep);
    const text = try deep.sourceText(allocator, null);
    try std.testing.expectEqual(@as(usize, 200_001), text.len);
    try std.testing.expectEqual(@as(u8, '7'), text[100_000]);

    try std.testing.expectError(error.StringTooLarge, deep.sourceText(allocator, 10));
}

test "value: sourceText enforces the length limit partway through a nested list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const left = [_]?Value{ .{ .int = 1 }, .{ .int = 2 } };
    const right = [_]?Value{ .{ .int = 3 }, .{ .int = 4 } };
    const outer = [_]?Value{ .{ .list = &left }, .{ .list = &right } };
    const value: Value = .{ .list = &outer };

    const expected = "[[1 2] [3 4]]";
    try std.testing.expectEqualStrings(expected, try value.sourceText(allocator, expected.len));
    try std.testing.expectError(error.StringTooLarge, value.sourceText(allocator, expected.len - 1));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try value.format(&writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "value: format keeps a whole float's .0, so an int and a float never print alike" {
    const cases = [_]struct { value: Value, source: []const u8 }{
        .{ .value = .{ .float = 2.0 }, .source = "2.0" },
        .{ .value = .{ .float = -3.0 }, .source = "-3.0" },
        .{ .value = .{ .float = 0.0 }, .source = "0.0" },
        .{ .value = .{ .float = 2.5 }, .source = "2.5" },
        .{ .value = .{ .int = 2 }, .source = "2" },
        .{ .value = .{ .list = &.{ .{ .float = 2.0 }, .{ .int = 1 } } }, .source = "[2.0 1]" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try case.value.format(&writer);
        try std.testing.expectEqualStrings(case.source, writer.buffered());
    }
}

test "value: format and sourceText write a lone scalar the same way" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const values = [_]Value{ .{ .int = 5 }, .{ .float = 2.5 }, .{ .float = 2.0 }, .{ .string = "a \"b\"" } };
    for (values) |value| {
        var buffer: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try value.format(&writer);
        try std.testing.expectEqualStrings(writer.buffered(), try value.sourceText(allocator, null));
    }
}
