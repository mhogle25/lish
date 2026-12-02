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

    pub fn expr(self: AstBuilder, id: []const u8) ExprBuilder {
        return .{
            .builder = self,
            .id = id,
            .args = .empty,
            .meta_type = .standard,
            .sticky_err = null,
        };
    }

    pub fn list(self: AstBuilder) ExprBuilder {
        return .{
            .builder = self,
            .id = ast_mod.LIST_ID,
            .args = .empty,
            .meta_type = .list_literal,
            .sticky_err = null,
        };
    }

    pub fn block(self: AstBuilder) ExprBuilder {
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
pub const ExprBuilder = struct {
    builder: AstBuilder,
    id: []const u8,
    args: std.ArrayList(*const AstNode),
    meta_type: AstExpression.MetaType,
    sticky_err: ?Allocator.Error,

    pub fn arg(self: *ExprBuilder, node: *const AstNode) *ExprBuilder {
        self.args.append(self.builder.allocator, node) catch |err| {
            self.sticky_err = err;
        };
        return self;
    }

    pub fn asTopLevel(self: *ExprBuilder) *ExprBuilder {
        self.meta_type = .top_level;
        return self;
    }

    pub fn build(self: *ExprBuilder) Allocator.Error!*const AstNode {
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

fn expectExpr(node: *const AstNode, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializer_mod.serializeExpression(node, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn expectMacro(macro_def: AstMacro, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializer_mod.serializeMacro(macro_def, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "builder: leaf nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    try expectExpr(try builder.int(42), "42");
    try expectExpr(try builder.float(3.14), "3.14");
    try expectExpr(try builder.string("hello"), "hello");
    try expectExpr(try builder.string("hello world"), "\"hello world\"");
    try expectExpr(try builder.scope("x"), ":x");
    try expectExpr(try builder.call("none"), "$none");
}

test "builder: call vs string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    try expectExpr(try builder.call("some"), "$some");
    try expectExpr(try builder.string("some"), "some");
}

test "builder: simple expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expr("+");
    const node = try expression.arg(try builder.int(1)).arg(try builder.int(2)).build();
    try expectExpr(node, "+ 1 2");
}

test "builder: nested expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var inner = builder.expr("+");
    const inner_node = try inner.arg(try builder.int(1)).arg(try builder.int(2)).build();

    var outer = builder.expr("+");
    const root = try outer.arg(inner_node).arg(try builder.int(3)).build();
    try expectExpr(root, "+ (+ 1 2) 3");
}

test "builder: scope thunk arg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expr("*");
    const node = try expression.arg(try builder.scope("x")).arg(try builder.int(2)).build();
    try expectExpr(node, "* :x 2");
}

test "builder: asTopLevel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var expression = builder.expr("+");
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
    try expectExpr(node, "list 1 2 3");
}

test "builder: block literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var say1 = builder.expr("say");
    var say2 = builder.expr("say");
    var block = builder.block();
    const node = try block
        .arg(try say1.arg(try builder.string("hello")).build())
        .arg(try say2.arg(try builder.string("world")).build())
        .build();
    try std.testing.expectEqual(AstExpression.MetaType.block_literal, node.body.expression.meta.meta_type);
    try expectExpr(node, "proc (say hello) (say world)");
}

test "builder: list vs expr list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var list = builder.list();
    const list_node = try list.arg(try builder.int(1)).build();
    try std.testing.expectEqual(AstExpression.MetaType.list_literal, list_node.body.expression.meta.meta_type);

    var expression = builder.expr("list");
    const expr_node = try expression.arg(try builder.int(1)).build();
    try std.testing.expectEqual(AstExpression.MetaType.standard, expr_node.body.expression.meta.meta_type);
}

test "builder: macro with value param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_eb = builder.expr("*");
    const body_node = try body_eb.arg(try builder.scope("x")).arg(try builder.int(2)).build();

    var macro = builder.macro("double");
    const macro_def = try macro.param("x").body(body_node);
    try expectMacro(macro_def, "double x | * :x 2 ;");
}

test "builder: macro with deferred param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_eb = builder.expr("proc");
    const body_node = try body_eb
        .arg(try builder.scope("action"))
        .arg(try builder.scope("action"))
        .build();

    var macro = builder.macro("do-twice");
    const macro_def = try macro.deferredParam("action").body(body_node);
    try expectMacro(macro_def, "do-twice ~action | proc :action :action ;");
}

test "builder: macro with no params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var body_eb = builder.expr("say");
    const body_node = try body_eb.arg(try builder.string("hello")).build();

    var macro = builder.macro("greet");
    const macro_def = try macro.body(body_node);
    try expectMacro(macro_def, "greet | say hello ;");
}

test "builder: complex macro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder = AstBuilder.init(arena.allocator());

    var concat_eb = builder.expr("concat");
    const concat_node = try concat_eb
        .arg(try builder.string("hello "))
        .arg(try builder.scope("name"))
        .build();

    var say_eb = builder.expr("say");
    const say_node = try say_eb.arg(concat_node).build();

    var macro = builder.macro("greet");
    const macro_def = try macro.param("name").body(say_node);
    try expectMacro(macro_def, "greet name | say (concat \"hello \" :name) ;");
}
