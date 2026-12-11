const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Expression = exec.Expression;
const Thunk = exec.Thunk;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const APPLY_ID = "apply";
const KNOWN_ID = "known";
const OPS_ID = "ops";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "meta");
    try group.register(APPLY_ID, Operation.fromFn(applyOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .type = .string }, Param{ .name = "list", .type = .list } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Call the operation named by the first argument with the elements of the list as its arguments.",
    }));

    try group.register(KNOWN_ID, Operation.fromFn(knownOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "name", .type = .{ .one_of = .{ .members = &.{ .string, .none } } } }}, .returns = .{ .one_of = .{ .members = &.{ .string, .none } } } },
        .description = "Returns the name when it is a registered operation or macro, else $none.",
    }));

    try group.register(OPS_ID, Operation.fromFn(opsOp, .{
        .signature = .{ .returns = .list },
        .description = "Returns a list of all registered operation and macro names.",
    }));
}

fn applyOp(args: Args) ExecutionError!?Value {
    try args.expectCount(APPLY_ID, 2);
    const id_value = try args.at(0).resolve(APPLY_ID);
    if (id_value.asString() == null) return args.env.failFmt(.type_mismatch, "'" ++ APPLY_ID ++ "' expects an operation name, got {s}", .{id_value.typeName()});
    const list = try args.at(1).resolveList(APPLY_ID);

    const allocator = args.env.allocator;
    const id_thunk = try exec.makeValueLiteral(allocator, exec.Position.synthetic, id_value);
    const thunks = try allocator.alloc(*const Thunk, list.len);
    for (list, 0..) |item, i| {
        thunks[i] = try exec.makeValueLiteral(allocator, exec.Position.synthetic, item);
    }

    const expression = Expression{ .name = id_thunk, .args = thunks };
    return args.env.processExpression(expression, args.scope);
}

fn knownOp(args: Args) ExecutionError!?Value {
    try args.expectCount(KNOWN_ID, 1);
    const value = try args.at(0).get() orelse return null;
    const name = value.asString() orelse return null;
    if (name.len == 0) return null;
    if (args.env.registry.resolveId(name) == null) return null;
    return value;
}

fn opsOp(args: Args) ExecutionError!?Value {
    try args.expectCount(OPS_ID, 0);

    const allocator = args.env.allocator;
    const registry = args.env.registry;

    var names = std.ArrayList(?Value).empty;
    try names.ensureTotalCapacity(allocator, registry.operationCount() + registry.macroCount());

    var operations = registry.operationIterator();
    while (operations.next()) |entry| {
        const owned = try allocator.dupe(u8, entry.key_ptr.*);
        names.appendAssumeCapacity(.{ .string = owned });
    }

    var macros = registry.macroIterator();
    while (macros.next()) |entry| {
        const owned = try allocator.dupe(u8, entry.key_ptr.*);
        names.appendAssumeCapacity(.{ .string = owned });
    }

    return .{ .list = names.items };
}

const testing = @import("testing.zig");
const builtins = @import("../builtins.zig");
const process = @import("../process.zig");

fn attackOp(_: Args) ExecutionError!?Value {
    return null;
}

test "ops: in a child, lists every name up the chain exactly once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var base = Registry.init(allocator);
    try builtins.registerAll(&base, allocator);
    base.freeze();
    var child = try Registry.initChild(allocator, &base);
    try child.registerOperation(allocator, "attack", Operation.fromFn(attackOp, .{ .signature = .{ .params = &.{}, .returns = .none }, .description = "Only the child has it." }));

    var env = exec.Env{ .registry = &child, .allocator = allocator };
    const names = switch (try process.processRaw(&env, "ops", null)) {
        .ok => |value| (value orelse return error.TestExpectedValue).list,
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(base.operationCount() + 1, names.len);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (names) |name| {
        const result = try seen.getOrPut(allocator, (name orelse return error.TestExpectedValue).string);
        try std.testing.expect(!result.found_existing);
    }
    try std.testing.expect(seen.contains("attack"));
    try std.testing.expect(seen.contains("+"));
}

test "apply: a name that isn't a string is apply's own argument error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const message = try testing.runtimeErrorMessage(arena.allocator(), "apply (list 1) [2]");
    try std.testing.expectEqualStrings("'apply' expects an operation name, got list", message);
}

test "known: built-in op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "known \"+\"");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("+", result.?.string);
}

test "known: unregistered name returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "known \"nonexistent-op-xyz\"");
    try std.testing.expect(result == null);
}

test "known: non-string arg returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "known 42");
    try std.testing.expect(result == null);
}

test "known: null arg returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "known $none");
    try std.testing.expect(result == null);
}

test "known: empty string returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "known \"\"");
    try std.testing.expect(result == null);
}

test "known: chains with or for fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "apply (or (known \"missing\") \"+\") [10 20]");
    try std.testing.expectEqual(@as(i64, 30), result.?.int);
}

test "ops: returns a list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "ops");
    try std.testing.expect(result != null);
    try std.testing.expect(result.? == .list);
    try std.testing.expect(result.?.list.len > 0);
}

test "ops: contains known built-ins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const has_plus = try testing.evaluateWithBuiltins(arena.allocator(), "in \"+\" (ops)");
    try std.testing.expect(has_plus != null);
    const has_map = try testing.evaluateWithBuiltins(arena.allocator(), "in \"map\" (ops)");
    try std.testing.expect(has_map != null);
    const has_let = try testing.evaluateWithBuiltins(arena.allocator(), "in \"let\" (ops)");
    try std.testing.expect(has_let != null);
}

test "ops: missing name not in list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const missing = try testing.evaluateWithBuiltins(arena.allocator(), "in \"nonexistent-xyz\" (ops)");
    try std.testing.expect(missing == null);
}

test "ops: accepts no arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "ops 5");
    try std.testing.expectError(error.RuntimeError, result);
}

test "ops: includes registered macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parser = @import("../parser.zig");
    const validation = @import("../validation.zig");

    var registry = Registry.init(allocator);
    builtins.registerAll(&registry, allocator) catch return error.OutOfMemory;

    const macro_load = try process.loadMacroModule(&registry, "triple x | * :x 3 ;");
    try std.testing.expect(macro_load == .ok);

    var env = testing.makeTestEnv(allocator, &registry);
    const scope = exec.Scope.EMPTY;

    const ast_root = try parser.parse(allocator, "in \"triple\" (ops)");
    const validated = try validation.validate(allocator, ast_root);

    const result = switch (validated) {
        .ok => |unit| try unit.root.run(&env, &scope),
        .err => return error.RuntimeError,
    };
    try std.testing.expect(result != null);
}

test "known: registered macro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parser = @import("../parser.zig");
    const validation = @import("../validation.zig");

    var registry = Registry.init(allocator);
    builtins.registerAll(&registry, allocator) catch return error.OutOfMemory;

    const macro_load = try process.loadMacroModule(&registry, "double x | * :x 2 ;");
    try std.testing.expect(macro_load == .ok);

    var env = testing.makeTestEnv(allocator, &registry);
    const scope = exec.Scope.EMPTY;

    const ast_root = try parser.parse(allocator, "known \"double\"");
    const validated = try validation.validate(allocator, ast_root);

    const result = switch (validated) {
        .ok => |unit| try unit.root.run(&env, &scope),
        .err => return error.RuntimeError,
    };

    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("double", result.?.string);
}
