const std = @import("std");
const ast_mod = @import("ast.zig");
const macro_parser_mod = @import("macro_parser.zig");
const val_mod = @import("value.zig");

const Allocator = std.mem.Allocator;
const AstNode = ast_mod.AstNode;
const AstExpression = ast_mod.AstExpression;
const AstMacro = macro_parser_mod.AstMacro;
const AstMacroParam = macro_parser_mod.AstMacroParam;
const Value = val_mod.Value;

/// Every node it makes is owned by its allocator, typically an arena.
pub const AstBuilder = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) AstBuilder {
        return .{ .allocator = allocator };
    }

    pub fn int(self: AstBuilder, value: i64) Allocator.Error!*const AstNode {
        return ast_mod.makeValueLiteral(self.allocator, ast_mod.Position.synthetic, .{ .int = value });
    }

    pub fn float(self: AstBuilder, value: f64) Allocator.Error!*const AstNode {
        return ast_mod.makeValueLiteral(self.allocator, ast_mod.Position.synthetic, .{ .float = value });
    }

    pub fn string(self: AstBuilder, value: []const u8) Allocator.Error!*const AstNode {
        return ast_mod.makeValueLiteral(self.allocator, ast_mod.Position.synthetic, .{ .string = value });
    }

    pub fn scope(self: AstBuilder, name: []const u8) Allocator.Error!*const AstNode {
        const id_node = try ast_mod.makeValueLiteral(self.allocator, ast_mod.Position.synthetic, .{ .string = name });
        return ast_mod.makeScopeThunk(self.allocator, ast_mod.Position.synthetic, id_node);
    }

    pub fn call(self: AstBuilder, name: []const u8) Allocator.Error!*const AstNode {
        const id_node = try ast_mod.makeValueLiteral(self.allocator, ast_mod.Position.synthetic, .{ .string = name });
        return ast_mod.makeExpression(self.allocator, ast_mod.Position.synthetic, id_node, &.{}, null, null, .{ .meta_type = .single_term });
    }

    pub fn expression(self: AstBuilder, id: []const u8) ExpressionBuilder {
        return .{
            .builder = self,
            .id = id,
            .args = .empty,
            .meta_type = .standard,
            .sticky_err = null,
        };
    }

    pub fn list(self: AstBuilder) ExpressionBuilder {
        return .{
            .builder = self,
            .id = ast_mod.LIST_ID,
            .args = .empty,
            .meta_type = .list_literal,
            .sticky_err = null,
        };
    }

    pub fn block(self: AstBuilder) ExpressionBuilder {
        return .{
            .builder = self,
            .id = ast_mod.BLOCK_ID,
            .args = .empty,
            .meta_type = .block_literal,
            .sticky_err = null,
        };
    }

    pub fn macro(self: AstBuilder, name: []const u8) MacroBuilder {
        return .{
            .builder = self,
            .name = name,
            .params = .empty,
            .sticky_err = null,
        };
    }
};

/// Keeps an out-of-memory error until `build`, so calls can chain.
pub const ExpressionBuilder = struct {
    builder: AstBuilder,
    id: []const u8,
    args: std.ArrayList(*const AstNode),
    meta_type: AstExpression.MetaType,
    sticky_err: ?Allocator.Error,

    pub fn arg(self: *ExpressionBuilder, node: *const AstNode) *ExpressionBuilder {
        self.args.append(self.builder.allocator, node) catch |err| {
            self.sticky_err = err;
        };
        return self;
    }

    pub fn asTopLevel(self: *ExpressionBuilder) *ExpressionBuilder {
        self.meta_type = .top_level;
        return self;
    }

    pub fn build(self: *ExpressionBuilder) Allocator.Error!*const AstNode {
        if (self.sticky_err) |err| return err;
        const id_node = try ast_mod.makeValueLiteral(self.builder.allocator, ast_mod.Position.synthetic, .{ .string = self.id });
        const args_slice = try self.args.toOwnedSlice(self.builder.allocator);
        return ast_mod.makeExpression(self.builder.allocator, ast_mod.Position.synthetic, id_node, args_slice, null, null, .{ .meta_type = self.meta_type });
    }
};

pub const MacroBuilder = struct {
    builder: AstBuilder,
    name: []const u8,
    params: std.ArrayList(AstMacroParam),
    sticky_err: ?Allocator.Error,

    pub fn param(self: *MacroBuilder, name: []const u8) *MacroBuilder {
        self.params.append(self.builder.allocator, .{ .valid = .{
            .id = name,
            .param_type = .value,
        } }) catch |err| {
            self.sticky_err = err;
        };
        return self;
    }

    pub fn deferredParam(self: *MacroBuilder, name: []const u8) *MacroBuilder {
        self.params.append(self.builder.allocator, .{ .valid = .{
            .id = name,
            .param_type = .deferred,
        } }) catch |err| {
            self.sticky_err = err;
        };
        return self;
    }

    pub fn body(self: *MacroBuilder, body_node: *const AstNode) Allocator.Error!AstMacro {
        if (self.sticky_err) |err| return err;
        const params_slice = try self.params.toOwnedSlice(self.builder.allocator);
        return AstMacro{
            .id = .{ .valid = .{ .name = self.name } },
            .parameters = params_slice,
            .body = body_node,
        };
    }
};

const serializer_mod = @import("serializer.zig");

fn expectExpression(node: *const AstNode, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializer_mod.serializeExpression(node, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn expectMacro(macro_definition: AstMacro, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializer_mod.serializeMacro(macro_definition, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "builder: leaf nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    try expectExpression(try builder.int(42), "42");
    try expectExpression(try builder.float(3.14), "3.14");
    try expectExpression(try builder.string("hello"), "hello");
    try expectExpression(try builder.string("hello world"), "\"hello world\"");
    try expectExpression(try builder.scope("x"), ":x");
    try expectExpression(try builder.call("none"), "$none");
}

test "builder: call vs string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    try expectExpression(try builder.call("some"), "$some");
    try expectExpression(try builder.string("some"), "some");
}

test "builder: simple expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expression("+");
    const node = try expression.arg(try builder.int(1)).arg(try builder.int(2)).build();
    try expectExpression(node, "+ 1 2");
}

test "builder: nested expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var inner = builder.expression("+");
    const inner_node = try inner.arg(try builder.int(1)).arg(try builder.int(2)).build();

    var outer = builder.expression("+");
    const root = try outer.arg(inner_node).arg(try builder.int(3)).build();
    try expectExpression(root, "+ (+ 1 2) 3");
}

test "builder: scope thunk arg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expression("*");
    const node = try expression.arg(try builder.scope("x")).arg(try builder.int(2)).build();
    try expectExpression(node, "* :x 2");
}

test "builder: asTopLevel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expression("+");
    const node = try expression.arg(try builder.int(1)).asTopLevel().build();
    try std.testing.expectEqual(
        AstExpression.MetaType.top_level,
        node.body.expression.meta.meta_type,
    );
}

test "builder: list literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var list = builder.list();
    const node = try list.arg(try builder.int(1)).arg(try builder.int(2)).arg(try builder.int(3)).build();
    try std.testing.expectEqual(AstExpression.MetaType.list_literal, node.body.expression.meta.meta_type);
    try expectExpression(node, "list 1 2 3");
}

test "builder: block literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var say1 = builder.expression("say");
    var say2 = builder.expression("say");
    var block = builder.block();
    const node = try block
        .arg(try say1.arg(try builder.string("hello")).build())
        .arg(try say2.arg(try builder.string("world")).build())
        .build();
    try std.testing.expectEqual(AstExpression.MetaType.block_literal, node.body.expression.meta.meta_type);
    try expectExpression(node, "proc (say hello) (say world)");
}

test "builder: list vs expression list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var list = builder.list();
    const list_node = try list.arg(try builder.int(1)).build();
    try std.testing.expectEqual(AstExpression.MetaType.list_literal, list_node.body.expression.meta.meta_type);

    var expression = builder.expression("list");
    const expression_node = try expression.arg(try builder.int(1)).build();
    try std.testing.expectEqual(AstExpression.MetaType.standard, expression_node.body.expression.meta.meta_type);
}

test "builder: macro with value param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_builder = builder.expression("*");
    const body_node = try body_builder.arg(try builder.scope("x")).arg(try builder.int(2)).build();

    var macro = builder.macro("double");
    const macro_definition = try macro.param("x").body(body_node);
    try expectMacro(macro_definition, "double x | * :x 2 ;");
}

test "builder: macro with deferred param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_builder = builder.expression("proc");
    const body_node = try body_builder
        .arg(try builder.scope("action"))
        .arg(try builder.scope("action"))
        .build();

    var macro = builder.macro("do-twice");
    const macro_definition = try macro.deferredParam("action").body(body_node);
    try expectMacro(macro_definition, "do-twice ~action | proc :action :action ;");
}

test "builder: macro with no params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_builder = builder.expression("say");
    const body_node = try body_builder.arg(try builder.string("hello")).build();

    var macro = builder.macro("greet");
    const macro_definition = try macro.body(body_node);
    try expectMacro(macro_definition, "greet | say hello ;");
}

test "builder: complex macro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var concat_builder = builder.expression("concat");
    const concat_node = try concat_builder
        .arg(try builder.string("hello "))
        .arg(try builder.scope("name"))
        .build();

    var say_builder = builder.expression("say");
    const say_node = try say_builder.arg(concat_node).build();

    var macro = builder.macro("greet");
    const macro_definition = try macro.param("name").body(say_node);
    try expectMacro(macro_definition, "greet name | say (concat \"hello \" :name) ;");
}
