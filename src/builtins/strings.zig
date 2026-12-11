const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const helpers = @import("helpers.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const string_param = [_]Param{.{ .name = "string", .type = .string }};
const pattern_target = [_]Param{ .{ .name = "pattern", .type = .string }, .{ .name = "target", .type = .string } };
const needle_haystack = [_]Param{ .{ .name = "needle" }, .{ .name = "haystack", .type = .collection } };

const CONCAT_ID = "concat";
const JOIN_ID = "join";
const SPLIT_ID = "split";
const CHARS_ID = "chars";
const LINES_ID = "lines";
const TRIM_ID = "trim";
const UPPER_ID = "upper";
const LOWER_ID = "lower";
const REPLACE_ID = "replace";
const FORMAT_ID = "format";
const PREFIX_ID = "prefix";
const SUFFIX_ID = "suffix";
const IN_ID = "in";
const FIND_ID = "find";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "strings");

    // String
    try group.register(CONCAT_ID, Operation.fromFn(concatOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "b", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic } }, .returns = .string },
        .description = "Concatenate all arguments into one string.",
    }));

    try group.register(JOIN_ID, Operation.fromFn(joinOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "separator", .type = .string }, Param{ .name = "a", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "b", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic } }, .returns = .string },
        .description = "Join the remaining arguments into a string separated by the first.",
    }));

    try group.register(SPLIT_ID, Operation.fromFn(splitOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "separator", .type = .string }, Param{ .name = "string", .type = .string } }, .returns = .list },
        .description = "Split a string on a separator into a list of pieces.",
    }));

    try group.register(CHARS_ID, Operation.fromFn(charsOp, .{
        .signature = .{ .params = &string_param, .returns = .list },
        .description = "Split a string into a list of its single-character strings.",
    }));

    try group.register(LINES_ID, Operation.fromFn(linesOp, .{
        .signature = .{ .params = &string_param, .returns = .list },
        .description = "Split a string into a list of its lines.",
    }));

    try group.register(TRIM_ID, Operation.fromFn(trimOp, .{
        .signature = .{ .params = &string_param, .returns = .string },
        .description = "Strip leading and trailing whitespace.",
    }));

    try group.register(UPPER_ID, Operation.fromFn(upperOp, .{
        .signature = .{ .params = &string_param, .returns = .string },
        .description = "Convert to uppercase.",
    }));

    try group.register(LOWER_ID, Operation.fromFn(lowerOp, .{
        .signature = .{ .params = &string_param, .returns = .string },
        .description = "Convert to lowercase.",
    }));

    try group.register(REPLACE_ID, Operation.fromFn(replaceOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "pattern", .type = .string }, Param{ .name = "replacement", .type = .string }, Param{ .name = "target", .type = .string } }, .returns = .string },
        .description = "Replace every occurrence of a pattern with a replacement in the target string.",
    }));

    try group.register(FORMAT_ID, Operation.fromFn(formatOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "template", .type = .string }, Param{ .name = "arg", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic } }, .returns = .string },
        .description = "Fill each <> placeholder in the template with the following arguments in order.",
    }));

    // Predicates
    try group.register(PREFIX_ID, Operation.fromFn(prefixOp, .{
        .signature = .{ .params = &pattern_target, .returns = .{ .one_of = .{ .members = &.{ .string, .none } } } },
        .description = "When the target starts with the pattern, returns the remainder, else $none.",
    }));

    try group.register(SUFFIX_ID, Operation.fromFn(suffixOp, .{
        .signature = .{ .params = &pattern_target, .returns = .{ .one_of = .{ .members = &.{ .string, .none } } } },
        .description = "When the target ends with the pattern, returns the remainder, else $none.",
    }));

    try group.register(IN_ID, Operation.fromFn(inOp, .{
        .signature = .{ .params = &needle_haystack, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Membership test; returns the needle when found in the string or list, else $none.",
    }));

    try group.register(FIND_ID, Operation.fromFn(findOp, .{
        .signature = .{ .params = &needle_haystack, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Index of the needle within the string or list, else $none.",
    }));
}

fn concatOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(CONCAT_ID, 2);
    var result = std.ArrayList(u8).empty;
    var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    for (0..args.count()) |i| {
        const maybe_value = try args.at(i).get();
        if (maybe_value) |value| {
            const text = try exec.textOf(args.env, CONCAT_ID, value, &number_text);
            try helpers.checkStringLength(args.env, result.items.len + text.len);
            try result.appendSlice(args.env.allocator, text);
        }
    }
    return .{ .string = result.items };
}

fn joinOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(JOIN_ID, 3);
    var separator_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const separator = try args.at(0).resolveText(JOIN_ID, &separator_text);
    var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;

    var result = std.ArrayList(u8).empty;
    for (1..args.count()) |i| {
        if (i > 1) {
            try helpers.checkStringLength(args.env, result.items.len + separator.len);
            try result.appendSlice(args.env.allocator, separator);
        }
        const maybe_value = try args.at(i).get();
        if (maybe_value) |value| {
            const text = try exec.textOf(args.env, JOIN_ID, value, &number_text);

            try helpers.checkStringLength(args.env, result.items.len + text.len);
            try result.appendSlice(args.env.allocator, text);
        }
    }
    return .{ .string = result.items };
}

fn splitOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SPLIT_ID, 2);
    var separator_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const separator = try args.at(0).resolveText(SPLIT_ID, &separator_text);
    const target = try args.at(1).resolve(SPLIT_ID);
    const string = target.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ SPLIT_ID ++ "' expects a string as second argument, got {s}", .{target.typeName()});

    const allocator = args.env.allocator;
    var parts = std.ArrayList(?Value).empty;

    if (separator.len == 0) {
        for (0..string.len) |i| {
            try helpers.checkListLength(args.env, parts.items.len + 1);
            const character = try allocator.dupe(u8, string[i .. i + 1]);
            try parts.append(allocator, .{ .string = character });
        }
    } else {
        var remaining = string;
        while (std.mem.find(u8, remaining, separator)) |index| {
            try helpers.checkListLength(args.env, parts.items.len + 1);
            const part = try allocator.dupe(u8, remaining[0..index]);
            try parts.append(allocator, .{ .string = part });
            remaining = remaining[index + separator.len ..];
        }
        try helpers.checkListLength(args.env, parts.items.len + 1);
        const last_part = try allocator.dupe(u8, remaining);
        try parts.append(allocator, .{ .string = last_part });
    }

    return .{ .list = parts.items };
}

fn charsOp(args: Args) ExecutionError!?Value {
    try args.expectCount(CHARS_ID, 1);
    const value = try args.at(0).resolve(CHARS_ID);
    const string = value.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ CHARS_ID ++ "' expects a string, got {s}", .{value.typeName()});

    try helpers.checkListLength(args.env, string.len);
    return .{ .list = try helpers.lettersOf(args.env.allocator, string) };
}

fn linesOp(args: Args) ExecutionError!?Value {
    try args.expectCount(LINES_ID, 1);
    const value = try args.at(0).resolve(LINES_ID);
    const string = value.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ LINES_ID ++ "' expects a string, got {s}", .{value.typeName()});

    const allocator = args.env.allocator;
    var parts = std.ArrayList(?Value).empty;

    var remaining = string;
    while (std.mem.findScalar(u8, remaining, '\n')) |index| {
        try helpers.checkListLength(args.env, parts.items.len + 1);
        const raw = remaining[0..index];
        const trimmed = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        const part = try allocator.dupe(u8, trimmed);
        try parts.append(allocator, .{ .string = part });
        remaining = remaining[index + 1 ..];
    }
    if (remaining.len > 0) {
        try helpers.checkListLength(args.env, parts.items.len + 1);
        const trimmed = if (remaining[remaining.len - 1] == '\r') remaining[0 .. remaining.len - 1] else remaining;
        const part = try allocator.dupe(u8, trimmed);
        try parts.append(allocator, .{ .string = part });
    }
    return .{ .list = parts.items };
}

fn trimOp(args: Args) ExecutionError!?Value {
    try args.expectCount(TRIM_ID, 1);
    const value = try args.at(0).resolve(TRIM_ID);
    const string = value.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ TRIM_ID ++ "' expects a string, got {s}", .{value.typeName()});
    const trimmed = std.mem.trim(u8, string, " \t\n\r\x0b\x0c");
    const owned = try args.env.allocator.dupe(u8, trimmed);
    return .{ .string = owned };
}

fn upperOp(args: Args) ExecutionError!?Value {
    return convertCase(args, UPPER_ID, std.ascii.toUpper);
}

fn lowerOp(args: Args) ExecutionError!?Value {
    return convertCase(args, LOWER_ID, std.ascii.toLower);
}

fn convertCase(args: Args, comptime op: []const u8, comptime convert: fn (u8) u8) ExecutionError!?Value {
    try args.expectCount(op, 1);
    const value = try args.at(0).resolve(op);
    const string = value.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ op ++ "' expects a string, got {s}", .{value.typeName()});
    const result = try args.env.allocator.dupe(u8, string);
    for (result) |*character| character.* = convert(character.*);
    return .{ .string = result };
}

const ReplaceTexts = struct {
    pattern: []const u8,
    replacement: []const u8,
    target: []const u8,
};

fn replaceTexts(pattern: Value, replacement: Value, target: Value) ?ReplaceTexts {
    return .{
        .pattern = pattern.asString() orelse return null,
        .replacement = replacement.asString() orelse return null,
        .target = target.asString() orelse return null,
    };
}

fn replaceOp(args: Args) ExecutionError!?Value {
    try args.expectCount(REPLACE_ID, 3);
    const pattern_value = try args.at(0).resolve(REPLACE_ID);
    const replacement_value = try args.at(1).resolve(REPLACE_ID);
    const target_value = try args.at(2).resolve(REPLACE_ID);
    const texts = replaceTexts(pattern_value, replacement_value, target_value) orelse
        return args.env.failFmt(.type_mismatch, "'" ++ REPLACE_ID ++ "' expects string arguments (pattern, replacement, target), got {s}, {s}, {s}", .{ pattern_value.typeName(), replacement_value.typeName(), target_value.typeName() });

    const pattern = texts.pattern;
    const replacement = texts.replacement;
    const target = texts.target;
    const allocator = args.env.allocator;

    if (pattern.len == 0) return .{ .string = target };

    var result = std.ArrayList(u8).empty;
    var remaining = target;
    while (std.mem.find(u8, remaining, pattern)) |index| {
        try helpers.checkStringLength(args.env, result.items.len + index + replacement.len);
        try result.appendSlice(allocator, remaining[0..index]);
        try result.appendSlice(allocator, replacement);
        remaining = remaining[index + pattern.len ..];
    }
    try helpers.checkStringLength(args.env, result.items.len + remaining.len);
    try result.appendSlice(allocator, remaining);
    return .{ .string = result.items };
}

fn formatOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(FORMAT_ID, 1);
    const template_value = try args.at(0).resolve(FORMAT_ID);
    const template = template_value.asString() orelse return args.env.failFmt(.type_mismatch, "'" ++ FORMAT_ID ++ "' expects a string template as first argument, got {s}", .{template_value.typeName()});

    const allocator = args.env.allocator;
    var result = std.ArrayList(u8).empty;

    var remaining = template;
    var arg_index: usize = 1;
    while (std.mem.find(u8, remaining, "<>")) |index| {
        try helpers.checkStringLength(args.env, result.items.len + index);
        try result.appendSlice(allocator, remaining[0..index]);
        if (arg_index < args.count()) {
            const arg_val = try args.at(arg_index).get();
            if (arg_val) |value| {
                var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
                const text = try exec.textOf(args.env, FORMAT_ID, value, &number_text);

                try helpers.checkStringLength(args.env, result.items.len + text.len);
                try result.appendSlice(allocator, text);
            }
            arg_index += 1;
        }
        remaining = remaining[index + 2 ..];
    }
    try helpers.checkStringLength(args.env, result.items.len + remaining.len);
    try result.appendSlice(allocator, remaining);
    return .{ .string = result.items };
}

fn prefixOp(args: Args) ExecutionError!?Value {
    try args.expectCount(PREFIX_ID, 2);
    var pattern_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const pattern = try args.at(0).resolveText(PREFIX_ID, &pattern_text);
    const pattern_length = pattern.len;
    var target_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const target = try args.at(1).resolveText(PREFIX_ID, &target_text);
    if (!std.mem.startsWith(u8, target, pattern)) return null;
    const remainder = try args.env.allocator.dupe(u8, target[pattern_length..]);
    return .{ .string = remainder };
}

fn suffixOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SUFFIX_ID, 2);
    var pattern_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const pattern = try args.at(0).resolveText(SUFFIX_ID, &pattern_text);
    const pattern_length = pattern.len;
    var target_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const target = try args.at(1).resolveText(SUFFIX_ID, &target_text);
    if (!std.mem.endsWith(u8, target, pattern)) return null;
    const remainder = try args.env.allocator.dupe(u8, target[0 .. target.len - pattern_length]);
    return .{ .string = remainder };
}

fn inOp(args: Args) ExecutionError!?Value {
    try args.expectCount(IN_ID, 2);
    const needle = try args.at(0).resolve(IN_ID);
    const haystack = try args.at(1).resolve(IN_ID);
    return switch (haystack) {
        .string => |haystack_string| {
            var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
            const needle_string = try exec.textOf(args.env, IN_ID, needle, &number_text);

            if (std.mem.find(u8, haystack_string, needle_string) != null) return needle;
            return null;
        },
        .list => |items| {
            for (items) |item| {
                if (try val.optionalEql(needle, item, args.env.allocator)) return needle;
            }
            return null;
        },
        else => args.env.failFmt(.type_mismatch, "'" ++ IN_ID ++ "' expects a string or list as second argument, got {s}", .{haystack.typeName()}),
    };
}

fn findOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FIND_ID, 2);
    const needle = try args.at(0).resolve(FIND_ID);
    const haystack = try args.at(1).resolve(FIND_ID);
    return switch (haystack) {
        .string => |haystack_string| {
            var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
            const needle_string = try exec.textOf(args.env, FIND_ID, needle, &number_text);
            const index = std.mem.find(u8, haystack_string, needle_string) orelse return null;
            return .{ .int = @intCast(index) };
        },
        .list => |items| {
            for (items, 0..) |item, i| {
                if (try val.optionalEql(needle, item, args.env.allocator)) return .{ .int = @intCast(i) };
            }
            return null;
        },
        else => args.env.failFmt(.type_mismatch, "'" ++ FIND_ID ++ "' expects a string or list as second argument, got {s}", .{haystack.typeName()}),
    };
}

const testing = @import("testing.zig");

test "string: concat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "concat \"hello\" \" \" \"world\"");
    try std.testing.expectEqualStrings("hello world", result.?.string);
}

test "string: join" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "join \",\" \"a\" \"b\" \"c\"");
    try std.testing.expectEqualStrings("a,b,c", result.?.string);
}

test "string: chars splits to single-char strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "chars \"abc\"");
    const list = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("a", list[0].?.string);
    try std.testing.expectEqualStrings("b", list[1].?.string);
    try std.testing.expectEqualStrings("c", list[2].?.string);
}

test "string: chars on empty string returns empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "chars \"\"");
    try std.testing.expectEqual(@as(usize, 0), result.?.list.len);
}

test "string: lines splits on newlines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "lines \"a\\nb\\nc\"");
    const list = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("a", list[0].?.string);
    try std.testing.expectEqualStrings("b", list[1].?.string);
    try std.testing.expectEqualStrings("c", list[2].?.string);
}

test "string: lines strips trailing CR (CRLF input)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "lines \"a\\r\\nb\\r\\nc\"");
    const list = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("a", list[0].?.string);
    try std.testing.expectEqualStrings("b", list[1].?.string);
    try std.testing.expectEqualStrings("c", list[2].?.string);
}

test "string: lines on empty string returns empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "lines \"\"");
    try std.testing.expectEqual(@as(usize, 0), result.?.list.len);
}

test "string: lines with trailing newline doesn't produce phantom empty line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "lines \"a\\nb\\n\"");
    const list = result.?.list;
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("a", list[0].?.string);
    try std.testing.expectEqualStrings("b", list[1].?.string);
}

test "string: chars wrong arity fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "chars \"a\" \"b\"");
    try std.testing.expectError(error.RuntimeError, result);
}

test "string: lines on non-string fails with type_mismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "lines 42");
    try std.testing.expectError(error.RuntimeError, result);
}

test "string predicate: prefix returns remainder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "prefix \"hel\" \"hello\"");
    try std.testing.expectEqualStrings("lo", result.?.string);
}

test "string predicate: prefix full match returns empty string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "prefix \"hello\" \"hello\"");
    try std.testing.expectEqualStrings("", result.?.string);
}

test "string predicate: prefix falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "prefix \"xyz\" \"hello\"");
    try std.testing.expect(result == null);
}

test "string predicate: suffix returns remainder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "suffix \"llo\" \"hello\"");
    try std.testing.expectEqualStrings("he", result.?.string);
}

test "string predicate: suffix full match returns empty string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "suffix \"hello\" \"hello\"");
    try std.testing.expectEqualStrings("", result.?.string);
}

test "string predicate: suffix falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "suffix \"xyz\" \"hello\"");
    try std.testing.expect(result == null);
}

test "string predicate: in string returns needle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "in \"ell\" \"hello\"");
    try std.testing.expectEqualStrings("ell", result.?.string);
}

test "string predicate: in string falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "in \"xyz\" \"hello\"");
    try std.testing.expect(result == null);
}

test "string predicate: in list returns needle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "in 2 [1 2 3]");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "string predicate: in list falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "in 5 [1 2 3]");
    try std.testing.expect(result == null);
}

test "string: at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 0 \"hello\"");
    try std.testing.expectEqualStrings("h", result.?.string);
}

test "string: at out of bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 10 \"hello\"");
    try std.testing.expect(result == null);
}

test "string: first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first \"hello\"");
    try std.testing.expectEqualStrings("h", result.?.string);
}

test "string: first empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first \"\"");
    try std.testing.expect(result == null);
}

test "string: rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "rest \"hello\"");
    try std.testing.expectEqualStrings("ello", result.?.string);
}

test "string: rest single char" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "rest \"h\"");
    try std.testing.expectEqualStrings("", result.?.string);
}

test "string: reverse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "reverse \"hello\"");
    try std.testing.expectEqualStrings("olleh", result.?.string);
}

test "string: split basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "split \",\" \"a,b,c\"");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("a", items[0].?.string);
    try std.testing.expectEqualStrings("b", items[1].?.string);
    try std.testing.expectEqualStrings("c", items[2].?.string);
}

test "string: split no match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "split \",\" \"hello\"");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("hello", items[0].?.string);
}

test "string: split empty separator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "split \"\" \"abc\"");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("a", items[0].?.string);
    try std.testing.expectEqualStrings("b", items[1].?.string);
    try std.testing.expectEqualStrings("c", items[2].?.string);
}

test "string: trim whitespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "trim \"  hello  \"");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "string: trim no whitespace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "trim \"hello\"");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "string: upper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "upper \"hello\"");
    try std.testing.expectEqualStrings("HELLO", result.?.string);
}

test "string: lower" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "lower \"HELLO\"");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "string: replace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "replace \"o\" \"0\" \"hello world\"");
    try std.testing.expectEqualStrings("hell0 w0rld", result.?.string);
}

test "string: replace no match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "replace \"x\" \"y\" \"hello\"");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "string: format basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "format \"hello, <>!\" \"world\"");
    try std.testing.expectEqualStrings("hello, world!", result.?.string);
}

test "string: format multiple args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "format \"<> + <> = <>\" 1 2 3");
    try std.testing.expectEqualStrings("1 + 2 = 3", result.?.string);
}

test "string: format missing arg leaves placeholder empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "format \"a<>b\"");
    try std.testing.expectEqualStrings("ab", result.?.string);
}

test "string: concat renders list arguments as source text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "concat \"scores: \" [1 2 3]");
    try std.testing.expectEqualStrings("scores: [1 2 3]", result.?.string);
}

test "find: substring match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "find \"world\" \"hello world\"");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "find: substring miss returns none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "find \"zzz\" \"hello\"");
    try std.testing.expect(result == null);
}

test "find: list element match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "find 30 [10 20 30 40]");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "find: list element miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "find 99 [10 20 30]");
    try std.testing.expect(result == null);
}

test "find: first index when duplicates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "find 5 [1 5 5 5]");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "text arguments longer than 256 bytes: separators, prefix and suffix, panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    // A list's text is built in place, so a list past 256 characters is what a fixed buffer couldn't hold.
    const long = "(fillby 200 7)";

    const joined = try testing.evaluateWithBuiltins(memory, "join " ++ long ++ " \"x\" \"y\"");
    try std.testing.expect(joined.?.string.len > 400);

    const parts = try testing.evaluateWithBuiltins(memory, "split " ++ long ++ " (concat \"x\" " ++ long ++ " \"y\")");
    try std.testing.expectEqual(@as(usize, 2), parts.?.list.len);

    const rest = try testing.evaluateWithBuiltins(memory, "prefix " ++ long ++ " (concat " ++ long ++ " \"z\")");
    try std.testing.expectEqualStrings("z", rest.?.string);

    const front = try testing.evaluateWithBuiltins(memory, "suffix " ++ long ++ " (concat \"z\" " ++ long ++ ")");
    try std.testing.expectEqualStrings("z", front.?.string);

    var session = try @import("../session.zig").Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&@import("../builtins.zig").registerAll} },
    });
    defer session.deinit();
    const panicked = try session.execute("panic " ++ long);
    try std.testing.expect(panicked.runtime_err.message.len > 400);
}

test "a list's text is bounded by max_string_length" {
    var session = try @import("../session.zig").Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&@import("../builtins.zig").registerAll} },
        .bounds = .{ .max_string_length = 10 },
    });
    defer session.deinit();
    const result = try session.execute("concat (fillby 20 7) \"\"");
    try std.testing.expectEqualStrings("'concat': list text longer than max_string_length (10)", result.runtime_err.message);
}
