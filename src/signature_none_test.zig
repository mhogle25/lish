//! Every op's signature says whether each value param takes none: calling the op with none
//! there changes the outcome into a failure exactly when the param's type leaves none out.
//! A param counts only where a sample call really evaluates it: `(panic reached)` in its place must fire.
//! And an op seen returning none, in any of these calls, must have a return type that includes none.

const std = @import("std");
const exec = @import("exec.zig");
const val = @import("value.zig");
const parser = @import("parser.zig");
const validation = @import("validation.zig");
const builtins = @import("builtins.zig");
const random = @import("random.zig");
const repl = @import("repl.zig");

const Registry = exec.Registry;
const Param = exec.Param;
const LishType = val.LishType;
const Allocator = std.mem.Allocator;

/// A call with each argument's source text. An op may have several, so that each param is evaluated by one.
const Sample = struct {
    op: []const u8,
    arguments: []const []const u8 = &.{},
    /// How the call fails on its own: `panic` always does, and only fuel stops `while 1 1`.
    fails: ?exec.ErrorCategory = null,
    /// Runs per check, for an op that evaluates one argument picked at random.
    runs: usize = 1,
};

const REACHED_SOURCE = "(panic reached)";
const PROBE_FUEL = 10_000;

const SAMPLES = [_]Sample{
    .{ .op = "%", .arguments = &.{ "7", "2" } },
    .{ .op = "&", .arguments = &.{ "6", "3" } },
    .{ .op = "*", .arguments = &.{ "2", "3" } },
    .{ .op = "*%", .arguments = &.{ "2", "3" } },
    .{ .op = "**", .arguments = &.{ "2", "3" } },
    .{ .op = "**%", .arguments = &.{ "2", "3" } },
    .{ .op = "**?", .arguments = &.{ "2", "3" } },
    .{ .op = "*?", .arguments = &.{ "2", "3" } },
    .{ .op = "+", .arguments = &.{ "1", "2" } },
    .{ .op = "+%", .arguments = &.{ "1", "2" } },
    .{ .op = "+?", .arguments = &.{ "1", "2" } },
    .{ .op = "-", .arguments = &.{ "5", "2" } },
    .{ .op = "-%", .arguments = &.{ "5", "2" } },
    .{ .op = "-?", .arguments = &.{ "5", "2" } },
    .{ .op = "/", .arguments = &.{ "6", "2" } },
    .{ .op = "<", .arguments = &.{ "1", "2" } },
    .{ .op = "<<", .arguments = &.{ "1", "2" } },
    .{ .op = "<=", .arguments = &.{ "1", "2" } },
    .{ .op = ">", .arguments = &.{ "2", "1" } },
    .{ .op = ">=", .arguments = &.{ "2", "1" } },
    .{ .op = ">>", .arguments = &.{ "8", "1" } },
    .{ .op = "?", .arguments = &.{ "1", "6" } },
    .{ .op = "?<", .arguments = &.{ "1", "6" } },
    .{ .op = "??", .arguments = &.{ "a", "b" }, .runs = 64 },
    .{ .op = "^", .arguments = &.{ "6", "3" } },
    .{ .op = "abs", .arguments = &.{"-2"} },
    .{ .op = "all", .arguments = &.{ "x", "[1 2]", "(> :x 0)" } },
    .{ .op = "and", .arguments = &.{ "1", "2" } },
    .{ .op = "any", .arguments = &.{ "x", "[1 2]", "(> :x 1)" } },
    .{ .op = "apply", .arguments = &.{ "+", "[1 2]" } },
    .{ .op = "at", .arguments = &.{ "0", "[1 2]" } },
    .{ .op = "atan2", .arguments = &.{ "1.0", "1.0" } },
    .{ .op = "ceil", .arguments = &.{"1.5"} },
    .{ .op = "chars", .arguments = &.{"abc"} },
    .{ .op = "compare", .arguments = &.{ "1", "2" } },
    .{ .op = "concat", .arguments = &.{ "a", "b" } },
    .{ .op = "cos", .arguments = &.{"0.0"} },
    .{ .op = "count", .arguments = &.{ "x", "[1 2]", "(> :x 1)" } },
    .{ .op = "drop", .arguments = &.{ "1", "[1 2]" } },
    .{ .op = "e**", .arguments = &.{"1.0"} },
    .{ .op = "error", .arguments = &.{ "a", "b" } },
    .{ .op = "even", .arguments = &.{"2"} },
    .{ .op = "fillby", .arguments = &.{ "i", "3", ":i" } },
    .{ .op = "filter", .arguments = &.{ "x", "[1 2]", "(> :x 1)" } },
    .{ .op = "find", .arguments = &.{ "2", "[1 2]" } },
    .{ .op = "findby", .arguments = &.{ "x", "[1 2]", "(> :x 1)" } },
    .{ .op = "first", .arguments = &.{"[1 2]"} },
    .{ .op = "flat", .arguments = &.{ "[1 [2]]", "3" } },
    .{ .op = "flatten", .arguments = &.{ "[1 [2]]", "3" } },
    .{ .op = "float", .arguments = &.{"2"} },
    .{ .op = "floor", .arguments = &.{"1.5"} },
    .{ .op = "fold", .arguments = &.{ "sum", "0", "i", "3", ":i" } },
    .{ .op = "for", .arguments = &.{ "x", "[1 2]", ":x" } },
    .{ .op = "format", .arguments = &.{ "\"<> and <>\"", "a", "b" } },
    .{ .op = "given", .arguments = &.{ "v", "1", ":v", "no" } },
    .{ .op = "if", .arguments = &.{ "1", "2", "3" } },
    .{ .op = "if", .arguments = &.{ "$none", "2", "3" } },
    .{ .op = "in", .arguments = &.{ "2", "[1 2]" } },
    .{ .op = "inspect", .arguments = &.{"1"} },
    .{ .op = "int", .arguments = &.{"2.5"} },
    .{ .op = "is", .arguments = &.{ "1", "1" } },
    .{ .op = "isnt", .arguments = &.{ "1", "2" } },
    .{ .op = "join", .arguments = &.{ ",", "a", "b" } },
    .{ .op = "known", .arguments = &.{"+"} },
    .{ .op = "last", .arguments = &.{"[1 2]"} },
    .{ .op = "length", .arguments = &.{"[1 2]"} },
    .{ .op = "let", .arguments = &.{ "x", "1", ":x" } },
    .{ .op = "lines", .arguments = &.{"\"a\\nb\""} },
    .{ .op = "list", .arguments = &.{ "1", "2" } },
    .{ .op = "log", .arguments = &.{"1.0"} },
    .{ .op = "loop", .arguments = &.{ "i", "2", ":i" } },
    .{ .op = "lower", .arguments = &.{"ABC"} },
    .{ .op = "map", .arguments = &.{ "x", "[1 2]", ":x" } },
    .{ .op = "match", .arguments = &.{ "1", "1", "one", "other" } },
    .{ .op = "match", .arguments = &.{ "1", "2", "two", "other" } },
    .{ .op = "max", .arguments = &.{ "1", "2" } },
    .{ .op = "min", .arguments = &.{ "1", "2" } },
    .{ .op = "none" },
    .{ .op = "not", .arguments = &.{"1"} },
    .{ .op = "odd", .arguments = &.{"1"} },
    .{ .op = "ops" },
    .{ .op = "or", .arguments = &.{ "$none", "2" } },
    .{ .op = "panic", .arguments = &.{"stop"}, .fails = .user },
    .{ .op = "pipe", .arguments = &.{ "x", "1", "2" } },
    .{ .op = "prefix", .arguments = &.{ "ab", "abc" } },
    .{ .op = "proc", .arguments = &.{ "1", "2" } },
    .{ .op = "range", .arguments = &.{ "0", "3", "1" } },
    .{ .op = "reduce", .arguments = &.{ "sum", "0", "i", "[1 2]", ":i" } },
    .{ .op = "replace", .arguments = &.{ "a", "b", "abc" } },
    .{ .op = "rest", .arguments = &.{"[1 2]"} },
    .{ .op = "reverse", .arguments = &.{"[1 2]"} },
    .{ .op = "round", .arguments = &.{"1.5"} },
    .{ .op = "say", .arguments = &.{ "a", "b" } },
    .{ .op = "sin", .arguments = &.{"0.0"} },
    .{ .op = "slice", .arguments = &.{ "0", "1", "[1 2]" } },
    .{ .op = "some" },
    .{ .op = "sort", .arguments = &.{"[2 1]"} },
    .{ .op = "sortby", .arguments = &.{ "x", "[2 1]", ":x" } },
    .{ .op = "sortwith", .arguments = &.{ "a", "b", "[2 1]", "(compare :a :b)" } },
    .{ .op = "split", .arguments = &.{ ",", "a,b" } },
    .{ .op = "sqrt", .arguments = &.{"4.0"} },
    .{ .op = "string", .arguments = &.{"1"} },
    .{ .op = "suffix", .arguments = &.{ "bc", "abc" } },
    .{ .op = "take", .arguments = &.{ "1", "[1 2]" } },
    .{ .op = "trim", .arguments = &.{"\" a \""} },
    .{ .op = "type", .arguments = &.{"1"} },
    .{ .op = "unpack", .arguments = &.{ "a", "b", "[1 2]", ":a" } },
    .{ .op = "until", .arguments = &.{ "0", "3", "1" } },
    .{ .op = "upper", .arguments = &.{"abc"} },
    .{ .op = "when", .arguments = &.{ "1", "yes" } },
    .{ .op = "while", .arguments = &.{ "1", "1" }, .fails = .fuel_exhausted },
    .{ .op = "zip", .arguments = &.{ "[1 2]", "[3 4]" } },
    .{ .op = "|", .arguments = &.{ "1", "2" } },
    .{ .op = "~", .arguments = &.{"1"} },
    .{ .op = "autopair-insert", .arguments = &.{"1"} },
    .{ .op = "autopair-delete", .arguments = &.{"1"} },
    .{ .op = "bracket-expand", .arguments = &.{"1"} },
    .{ .op = "highlight", .arguments = &.{"1"} },
    .{ .op = "max-call-depth", .arguments = &.{"100"} },
    .{ .op = "fuel", .arguments = &.{"1000"} },
    .{ .op = "max-list-length", .arguments = &.{"100"} },
    .{ .op = "max-string-length", .arguments = &.{"100"} },
    .{ .op = "max-evaluation-bytes", .arguments = &.{"1000000"} },
    .{ .op = "macros", .arguments = &.{"no-such-folder"} },
    .{ .op = "indent-width", .arguments = &.{"4"} },
    .{ .op = "history-size", .arguments = &.{"100"} },
    .{ .op = "prompt", .arguments = &.{"lish"} },

    // Edge cases where an op may return none.
    .{ .op = "+?", .arguments = &.{ "9223372036854775807", "1" } },
    .{ .op = "-?", .arguments = &.{ "-9223372036854775808", "1" } },
    .{ .op = "*?", .arguments = &.{ "9223372036854775807", "2" } },
    .{ .op = "**?", .arguments = &.{ "2", "64" } },
    .{ .op = "/", .arguments = &.{ "1", "0" } },
    .{ .op = "%", .arguments = &.{ "1", "0" } },
    .{ .op = "apply", .arguments = &.{ "not", "[1]" } },
    .{ .op = "rest", .arguments = &.{"[]"} },
    .{ .op = "reverse", .arguments = &.{"[]"} },
    .{ .op = "inspect", .arguments = &.{"$none"} },
    .{ .op = "concat", .arguments = &.{ "$none", "$none" } },
    .{ .op = "unpack", .arguments = &.{ "a", "[]", ":a" } },

    // A body that produces none.
    .{ .op = "fold", .arguments = &.{ "sum", "0", "i", "3", "$none" } },
    .{ .op = "given", .arguments = &.{ "v", "1", "$none" } },
    .{ .op = "pipe", .arguments = &.{ "x", "1", "$none" } },
    .{ .op = "proc", .arguments = &.{ "1", "$none" } },
    .{ .op = "reduce", .arguments = &.{ "sum", "0", "i", "[1 2]", "$none" } },
    .{ .op = "map", .arguments = &.{ "x", "[1 2]", "$none" } },
    .{ .op = "findby", .arguments = &.{ "x", "[1 2]", "$none" } },
    .{ .op = "sortby", .arguments = &.{ "x", "[2 1]", "$none" } },
    .{ .op = "fillby", .arguments = &.{ "i", "2", "$none" } },
};

const Outcome = union(enum) {
    ran,
    failed: exec.ErrorCategory,
};

/// Runs the samples, noting for each op a call that returned none.
const Prober = struct {
    allocator: Allocator,
    registry: *Registry,
    none_returns: std.StringHashMapUnmanaged([]const u8),

    fn init(allocator: Allocator, registry: *Registry) Prober {
        return .{ .allocator = allocator, .registry = registry, .none_returns = .empty };
    }

    fn run(self: *Prober, op: []const u8, source: []const u8) !Outcome {
        var discarded: std.Io.Writer.Discarding = .init(&.{});
        var env = exec.Env{ .registry = self.registry, .allocator = self.allocator, .io = std.testing.io, .stdout = &discarded.writer, .stderr = &discarded.writer };
        env.fuel_remaining = PROBE_FUEL;

        const ast_root = try parser.parse(self.allocator, source);
        const unit = switch (try validation.validate(self.allocator, ast_root)) {
            .ok => |unit| unit,
            .err => return error.SampleDoesNotParse,
        };
        const frame = try env.enterUnit(unit.unit_id, unit.site_count);
        defer env.exitUnit(frame);

        const result = unit.root.run(&env, &exec.Scope.EMPTY) catch |err| switch (err) {
            error.RuntimeError => return .{ .failed = (env.runtime_error orelse return error.RuntimeErrorWithoutReport).category },
            else => return err,
        };
        if (result == null) _ = try self.none_returns.getOrPutValue(self.allocator, op, source);
        return .ran;
    }

    /// Whether any of the sample's runs, with `replacement` at `index`, ends in `wanted`.
    fn anyRunEndsIn(self: *Prober, sample: Sample, index: usize, replacement: []const u8, wanted: Outcome) !bool {
        const source = try callSource(self.allocator, sample, index, replacement);
        for (0..sample.runs) |_| {
            if (std.meta.eql(try self.run(sample.op, source), wanted)) return true;
        }
        return false;
    }

    /// Whether the sample evaluates the param at `index`.
    fn reaches(self: *Prober, sample: Sample, index: usize) !bool {
        return self.anyRunEndsIn(sample, index, REACHED_SOURCE, .{ .failed = .user });
    }

    /// Whether none at `index` leaves the outcome as it was: running, or failing the sample's own way.
    fn takesNone(self: *Prober, sample: Sample, index: usize) !bool {
        const source = try callSource(self.allocator, sample, index, val.NONE_SOURCE);
        for (0..sample.runs) |_| {
            const outcome = try self.run(sample.op, source);
            if (outcome != .ran and !std.meta.eql(outcome, expectedOutcome(sample))) return false;
        }
        return true;
    }

    /// What the op's samples that evaluate this param say about none there.
    fn probe(self: *Prober, op: []const u8, params: []const Param, param_index: usize) !Verdict {
        var verdict: Verdict = .unreached;
        for (SAMPLES) |sample| {
            if (!std.mem.eql(u8, sample.op, op)) continue;
            const index = argumentIndex(params, param_index, sample.arguments.len) orelse continue;
            if (!try self.reaches(sample, index)) continue;

            const takes = try self.takesNone(sample, index);
            verdict = switch (verdict) {
                .unreached => .{ .takes_none = takes },
                .takes_none => |earlier| if (earlier == takes) verdict else .samples_disagree,
                .samples_disagree => verdict,
            };
        }
        return verdict;
    }
};

const Verdict = union(enum) {
    unreached,
    takes_none: bool,
    samples_disagree,
};

/// The call's source, with the argument at `index` (when given) replaced by `replacement`.
fn callSource(allocator: Allocator, sample: Sample, index: ?usize, replacement: []const u8) ![]const u8 {
    var source: std.Io.Writer.Allocating = .init(allocator);
    try source.writer.writeAll(sample.op);
    for (sample.arguments, 0..) |argument, argument_index| {
        try source.writer.writeByte(' ');
        try source.writer.writeAll(if (index == argument_index) replacement else argument);
    }
    return source.written();
}

/// The argument a param reads in a call of `count` arguments: params before a variadic one
/// count from the front, the variadic one is probed at its first argument, and params after it count from the back.
fn argumentIndex(params: []const Param, param_index: usize, count: usize) ?usize {
    const variadic = for (params, 0..) |param, index| {
        if (param.arity == .variadic) break index;
    } else params.len;

    const index = if (param_index <= variadic) param_index else count -| (params.len - param_index);
    return if (index < count) index else null;
}

fn expectedOutcome(sample: Sample) Outcome {
    const category = sample.fails orelse return .ran;
    return .{ .failed = category };
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

test "signatures: a type includes none exactly where the op takes none, and wherever it returned none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try builtins.registerAll(&registry, allocator);
    try random.registerAll(&registry, allocator);
    var config = repl.ReplConfig.init(allocator);
    try repl.registerConfigOps(&registry, &config, allocator);
    var prober = Prober.init(allocator, &registry);
    const none: LishType = .none;

    var problems: std.Io.Writer.Allocating = .init(allocator);
    for (SAMPLES) |sample| {
        if (registry.getOperation(sample.op) == null) {
            try problems.writer.print("{s}: a sample for an op that doesn't exist\n", .{sample.op});
            continue;
        }
        const outcome = try prober.run(sample.op, try callSource(allocator, sample, null, ""));
        if (!std.meta.eql(outcome, expectedOutcome(sample))) try problems.writer.print("{s}: the sample call ends {any}\n", .{ sample.op, outcome });
    }

    var names: std.ArrayList([]const u8) = .empty;
    var operations = registry.operationIterator();
    while (operations.next()) |entry| try names.append(allocator, entry.key_ptr.*);
    std.mem.sort([]const u8, names.items, {}, lessThan);

    for (names.items) |op| {
        const signature = (registry.getOperation(op) orelse unreachable).signature;
        for (signature.params, 0..) |param, param_index| {
            if (param.role != .value) continue;

            const says_none = try none.fits(param.type, allocator);
            switch (try prober.probe(op, signature.params, param_index)) {
                .unreached => try problems.writer.print("{s} {s}: no sample call evaluates it\n", .{ op, param.name }),
                .samples_disagree => try problems.writer.print("{s} {s}: its samples disagree on none\n", .{ op, param.name }),
                .takes_none => |takes| if (takes != says_none) {
                    try problems.writer.print("{s} {s}: takes none: {}, type says: {}\n", .{ op, param.name, takes, says_none });
                },
            }
        }
    }

    for (names.items) |op| {
        const source = prober.none_returns.get(op) orelse continue;
        const returns = (registry.getOperation(op) orelse unreachable).signature.returns;
        if (!try none.fits(returns, allocator)) try problems.writer.print("{s}: `{s}` returned none, but the return type leaves none out\n", .{ op, source });
    }

    if (problems.written().len > 0) {
        std.debug.print("{s}", .{problems.written()});
        return error.TestUnexpectedResult;
    }
}
