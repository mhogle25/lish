const std = @import("std");
const exec_mod = @import("exec.zig");
const value_mod = @import("value.zig");
const builtins_mod = @import("builtins.zig");
const stdlib_mod = @import("stdlib.zig");
const on_off_mod = @import("on_off.zig");
const random_mod = @import("random.zig");
const process_mod = @import("process.zig");
const session_mod = @import("session.zig");
const line_editor_mod = @import("line_editor.zig");
const diagnostics = @import("diagnostics.zig");

const Allocator = std.mem.Allocator;
const LineEditor = line_editor_mod.LineEditor;

const PIPED_INPUT_NAME = "<stdin>";

const HOME_SHORTHAND = "~";

const RED = "\x1b[31m";
const DIM = "\x1b[2m";
const RESET = "\x1b[0m";

pub const ExitStatus = enum(u8) {
    ok = 0,
    runtime_error = 1,
    syntax_error = 2,
};

pub const ReplColor = struct {
    errors: bool,
    results: bool,
};

const PIPED_COMMAND_LIMIT_MB = @divExact(line_editor_mod.PIPED_COMMAND_MAX_LENGTH, 1024 * 1024);

const op_autopair_insert = "autopair-insert";
const op_autopair_delete = "autopair-delete";
const op_bracket_expand = "bracket-expand";
const op_highlight = "highlight";
const op_max_call_depth = "max-call-depth";
const op_fuel = "fuel";
const op_max_list_length = "max-list-length";
const op_max_string_length = "max-string-length";
const op_max_evaluation_bytes = "max-evaluation-bytes";
const op_indent_width = "indent-width";
const op_history_size = "history-size";
const op_prompt = "prompt";

const Param = exec_mod.Param;
const on_off = [_]Param{.{ .name = "on", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .optional }};
const n_off = [_]Param{.{ .name = "n", .type = .{ .one_of = .{ .members = &.{ .int, .none } } } }};

pub fn writeResult(writer: *std.Io.Writer, value: value_mod.Value) std.Io.Writer.Error!void {
    try writer.writeAll("=> ");
    try value.format(writer);
}

pub const CONFIG_FILE_MAX_SIZE = 64 * 1024;

pub const ReplConfig = struct {
    autopair_insert: bool = true,
    autopair_delete: bool = true,
    bracket_expand: bool = true,
    highlight: bool = true,
    /// Spaces per Tab / indent level. Mirrors the editor default.
    indent_width: usize = 4,
    /// Lines of command history retained. Mirrors the history default.
    history_size: usize = 256,
    /// Input prompt, or null to use the editor's default. Owned.
    prompt: ?[]const u8 = null,
    macro_directories: std.ArrayList([]const u8) = .empty,
    bounds: exec_mod.Bounds = .{},
    allocator: Allocator,

    pub fn init(allocator: Allocator) ReplConfig {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReplConfig) void {
        for (self.macro_directories.items) |path| self.allocator.free(path);
        self.macro_directories.deinit(self.allocator);
        if (self.prompt) |prompt| self.allocator.free(prompt);
    }
};

fn setToggle(setting: *bool, args: exec_mod.Args, comptime op: []const u8) exec_mod.ExecutionError!?value_mod.Value {
    switch (args.count()) {
        0 => setting.* = true,
        1 => setting.* = (try args.at(0).get()) != null,
        else => |count| return args.env.failFmt(.arity_mismatch, "'" ++ op ++ "' expects 0 or 1 arguments, got {d}", .{count}),
    }

    return null;
}

fn autopairInsertOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setToggle(&config.autopair_insert, args, op_autopair_insert);
}

fn autopairDeleteOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setToggle(&config.autopair_delete, args, op_autopair_delete);
}

fn bracketExpandOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setToggle(&config.bracket_expand, args, op_bracket_expand);
}

fn highlightOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setToggle(&config.highlight, args, op_highlight);
}

fn maxCallDepthOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    const value = try args.single(op_max_call_depth);
    config.bounds.max_call_depth = try positiveInteger(args, op_max_call_depth, try value.resolveInt(op_max_call_depth));

    return null;
}

fn positiveInteger(args: exec_mod.Args, comptime op: []const u8, number: i64) exec_mod.ExecutionError!usize {
    if (number < 1) return args.env.failFmt(.invalid_argument, "'" ++ op ++ "' expects a positive integer, got {d}", .{number});
    return @intCast(number);
}

fn setLimit(limit: *?usize, args: exec_mod.Args, comptime op: []const u8) exec_mod.ExecutionError!?value_mod.Value {
    const value = try (try args.single(op)).get() orelse {
        limit.* = null;
        return null;
    };

    const number = value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ op ++ "' expects an integer or $off, got {s}", .{value.typeName()});
    limit.* = try positiveInteger(args, op, number);

    return null;
}

fn fuelOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setLimit(&config.bounds.fuel, args, op_fuel);
}

fn maxListLengthOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setLimit(&config.bounds.max_list_length, args, op_max_list_length);
}

fn maxStringLengthOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setLimit(&config.bounds.max_string_length, args, op_max_string_length);
}

fn maxEvaluationBytesOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    return setLimit(&config.bounds.max_evaluation_bytes, args, op_max_evaluation_bytes);
}

fn macrosOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try (try args.single(MACROS_ID)).resolveString(MACROS_ID, &path_buffer);
    const owned = try config.allocator.dupe(u8, path);

    config.macro_directories.append(config.allocator, owned) catch {
        config.allocator.free(owned);
        return error.OutOfMemory;
    };

    return null;
}

fn indentWidthOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    config.indent_width = try positiveInteger(args, op_indent_width, try (try args.single(op_indent_width)).resolveInt(op_indent_width));
    return null;
}

fn historySizeOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    config.history_size = try positiveInteger(args, op_history_size, try (try args.single(op_history_size)).resolveInt(op_history_size));
    return null;
}

fn promptOp(config: *ReplConfig, args: exec_mod.Args) exec_mod.ExecutionError!?value_mod.Value {
    var number_text: [exec_mod.NUMBER_TEXT_BYTES]u8 = undefined;
    const text = try (try args.single(op_prompt)).resolveText(op_prompt, &number_text);
    const owned = try config.allocator.dupe(u8, text);
    if (config.prompt) |old| config.allocator.free(old);
    config.prompt = owned;
    return null;
}

/// The REPL config file is `<config home>/lish/config.lish`.
pub const CONFIG_DIRECTORY_NAME = "lish";
pub const CONFIG_FILE_NAME = "config" ++ process_mod.LISH_EXTENSION;

fn configFilePath(environ: std.process.Environ, allocator: Allocator) Allocator.Error!?[]const u8 {
    if (environ.getPosix("XDG_CONFIG_HOME")) |config_home| return try std.Io.Dir.path.join(allocator, &.{ config_home, CONFIG_DIRECTORY_NAME, CONFIG_FILE_NAME });
    if (environ.getPosix("HOME")) |home| return try std.Io.Dir.path.join(allocator, &.{ home, ".config", CONFIG_DIRECTORY_NAME, CONFIG_FILE_NAME });
    return null;
}

/// Commented starter written by `--init-config`.
pub const STARTER_CONFIG =
    \\## lish REPL config. Evaluated once at startup.
    \\## Settings are ops; wrap several in `proc`. Booleans take $on / $off.
    \\
    \\proc
    \\  (indent-width 4)
    \\  (history-size 1000)
    \\  (prompt "> ")
    \\  (autopair-insert $on)
    \\  (bracket-expand $on)
    \\  (highlight $on)
    \\
;

pub const InitConfigResult = struct {
    /// Absolute config path; caller frees.
    path: []const u8,
    /// True if newly written, false if it already existed.
    created: bool,
};

pub fn initConfig(io: std.Io, environ: std.process.Environ, allocator: Allocator) !?InitConfigResult {
    const path = (try configFilePath(environ, allocator)) orelse return null;
    errdefer allocator.free(path);

    const working_directory = std.Io.Dir.cwd();
    working_directory.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            if (std.Io.Dir.path.dirname(path)) |directory| try working_directory.createDirPath(io, directory);
            try working_directory.writeFile(io, .{ .sub_path = path, .data = STARTER_CONFIG });
            return .{ .path = path, .created = true };
        },
        else => return err,
    };
    return .{ .path = path, .created = false };
}

const MACROS_ID = "macros";

pub fn registerConfigOps(registry: *exec_mod.Registry, config: *ReplConfig, allocator: Allocator) exec_mod.RegisterOperationError!void {
    const group = registry.group(allocator, "repl-config");
    try group.register(op_autopair_insert, exec_mod.Operation.fromBoundFn(ReplConfig, autopairInsertOp, config, .{
        .signature = .{ .params = &on_off, .returns = .none },
        .description = "REPL config: insert the matching closer when you type an opening bracket or quote.",
    }));

    try group.register(op_autopair_delete, exec_mod.Operation.fromBoundFn(ReplConfig, autopairDeleteOp, config, .{
        .signature = .{ .params = &on_off, .returns = .none },
        .description = "REPL config: delete the matching closer when you backspace an opening bracket.",
    }));

    try group.register(op_bracket_expand, exec_mod.Operation.fromBoundFn(ReplConfig, bracketExpandOp, config, .{
        .signature = .{ .params = &on_off, .returns = .none },
        .description = "REPL config: Alt+Enter inside a bracket pair expands it across lines; backspace collapses it.",
    }));

    try group.register(op_highlight, exec_mod.Operation.fromBoundFn(ReplConfig, highlightOp, config, .{
        .signature = .{ .params = &on_off, .returns = .none },
        .description = "REPL config: syntax highlighting of the input line.",
    }));

    try group.register(op_max_call_depth, exec_mod.Operation.fromBoundFn(ReplConfig, maxCallDepthOp, config, .{
        .signature = .{ .params = comptime &.{Param{ .name = "n" }}, .returns = .none },
        .description = "REPL config: maximum operation call-stack depth before recursion is stopped.",
    }));

    try group.register(op_fuel, exec_mod.Operation.fromBoundFn(ReplConfig, fuelOp, config, .{
        .signature = .{ .params = &n_off, .returns = .none },
        .description = "REPL config: maximum evaluation steps per expression, or $off to disable.",
    }));

    try group.register(op_max_list_length, exec_mod.Operation.fromBoundFn(ReplConfig, maxListLengthOp, config, .{
        .signature = .{ .params = &n_off, .returns = .none },
        .description = "REPL config: maximum list length, or $off to disable.",
    }));

    try group.register(op_max_string_length, exec_mod.Operation.fromBoundFn(ReplConfig, maxStringLengthOp, config, .{
        .signature = .{ .params = &n_off, .returns = .none },
        .description = "REPL config: maximum string length, or $off to disable.",
    }));

    try group.register(op_max_evaluation_bytes, exec_mod.Operation.fromBoundFn(ReplConfig, maxEvaluationBytesOp, config, .{
        .signature = .{ .params = &n_off, .returns = .none },
        .description = "REPL config: maximum bytes one evaluation may allocate, or $off to disable.",
    }));

    try group.register(MACROS_ID, exec_mod.Operation.fromBoundFn(ReplConfig, macrosOp, config, .{
        .signature = .{ .params = comptime &.{Param{ .name = "path" }}, .returns = .none },
        .description = "REPL config: load macros from a .lishmacro file or a folder of them; a leading ~/ is your home folder.",
    }));

    try group.register(op_indent_width, exec_mod.Operation.fromBoundFn(ReplConfig, indentWidthOp, config, .{
        .signature = .{ .params = comptime &.{Param{ .name = "n" }}, .returns = .none },
        .description = "REPL config: spaces per Tab / indent level.",
    }));

    try group.register(op_history_size, exec_mod.Operation.fromBoundFn(ReplConfig, historySizeOp, config, .{
        .signature = .{ .params = comptime &.{Param{ .name = "n" }}, .returns = .none },
        .description = "REPL config: lines of command history to retain.",
    }));

    try group.register(op_prompt, exec_mod.Operation.fromBoundFn(ReplConfig, promptOp, config, .{
        .signature = .{ .params = comptime &.{Param{ .name = "text" }}, .returns = .none },
        .description = "REPL config: the input prompt string.",
    }));

    try on_off_mod.register(registry, allocator);
}

pub const ConfigLoad = union(enum) {
    absent,
    unreadable: Unreadable,
    ran: Ran,

    pub const Unreadable = struct {
        path: []const u8,
        reason: std.Io.Dir.ReadFileAllocError,
    };

    pub const Ran = struct {
        path: []const u8,
        text: []const u8,
        result: process_mod.ProcessResult,
    };
};

pub const ConfigLoadError = exec_mod.RegisterOperationError || error{ParentNotFrozen};

/// What scripts and the REPL add on top of `registerCoreAndStdlib`.
pub const SCRIPT_FRAGMENTS = [_]process_mod.RegistryFragment{ &builtins_mod.registerOutput, &random_mod.registerAll };

/// What scripts and config files share: every op except `say` and `error`, plus the stdlib.
pub fn registerCoreAndStdlib(registry: *exec_mod.Registry, allocator: Allocator) exec_mod.RegisterOperationError!void {
    try builtins_mod.registerCore(registry, allocator);
    try stdlib_mod.register(registry, allocator);
}

/// The config file runs in a child of `shared`, which must be frozen. `arena` owns everything returned.
pub fn loadConfig(io: std.Io, environ: std.process.Environ, shared: *const exec_mod.Registry, config: *ReplConfig, arena: Allocator) ConfigLoadError!ConfigLoad {
    const path = (try configFilePath(environ, arena)) orelse return .absent;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, process_mod.readLimit(CONFIG_FILE_MAX_SIZE)) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        error.OutOfMemory => return error.OutOfMemory,
        else => |reason| return .{ .unreadable = .{ .path = path, .reason = reason } },
    };
    return .{ .ran = .{ .path = path, .text = text, .result = try applyConfig(shared, config, text, arena) } };
}

fn applyConfig(shared: *const exec_mod.Registry, config: *ReplConfig, text: []const u8, arena: Allocator) ConfigLoadError!process_mod.ProcessResult {
    var registry = try exec_mod.Registry.initChild(arena, shared);
    try registerConfigOps(&registry, config, arena);

    var env = exec_mod.Env{ .registry = &registry, .allocator = arena };
    return process_mod.processRaw(&env, text, null);
}

pub fn expandHome(allocator: Allocator, path: []const u8, home: ?[]const u8) Allocator.Error![]const u8 {
    const home_folder = home orelse return allocator.dupe(u8, path);
    if (std.mem.eql(u8, path, HOME_SHORTHAND)) return allocator.dupe(u8, home_folder);
    if (!std.mem.startsWith(u8, path, HOME_SHORTHAND ++ "/")) return allocator.dupe(u8, path);
    return std.Io.Dir.path.join(allocator, &.{ home_folder, path[HOME_SHORTHAND.len + 1 ..] });
}

pub fn writeProblems(stderr: *std.Io.Writer, source: diagnostics.Source, result: process_mod.ProcessResult, color: bool) std.Io.Writer.Error!void {
    switch (result) {
        .ok => {},
        .validation_err => |errors| for (errors) |problem| try diagnostics.writeValidationReport(stderr, source, problem, color),
        .runtime_err => |problem| try diagnostics.writeRuntimeReport(stderr, source, problem, color),
    }
}

/// A failed write to stdout or stderr is returned; stdout's `err` says why.
pub fn runRepl(
    session: *session_mod.Session,
    editor: *LineEditor,
    stdout: *std.Io.File.Writer,
    stderr: *std.Io.Writer,
    color: ReplColor,
) std.Io.Writer.Error!ExitStatus {
    var last: ExitStatus = .ok;
    while (true) {
        const read = editor.readLine() catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.OutOfMemory => return reportFailure(stderr, "out of memory", .{}),
            else => |terminal_failure| return reportFailure(stderr, "cannot use the terminal: {s}", .{@errorName(terminal_failure)}),
        };

        switch (read) {
            .eof => break,
            .too_long => |first_line| {
                try writeTooLong(stderr, first_line, color.errors);
                try stderr.flush();
                last = .syntax_error;
            },
            .line => |line| switch (try runLine(session, line, last, stdout, stderr, color)) {
                .quit => break,
                .status => |status| last = status,
            },
        }
    }
    return if (editor.is_terminal) .ok else last;
}

const LineOutcome = union(enum) {
    quit,
    status: ExitStatus,
};

fn runLine(
    session: *session_mod.Session,
    line: line_editor_mod.Line,
    last: ExitStatus,
    stdout: *std.Io.File.Writer,
    stderr: *std.Io.Writer,
    color: ReplColor,
) std.Io.Writer.Error!LineOutcome {
    const trimmed = std.mem.trim(u8, line.text, " \t\r");
    if (trimmed.len == 0) return .{ .status = last };

    if (std.mem.eql(u8, trimmed, "exit") or std.mem.eql(u8, trimmed, "quit")) return .quit;

    if (std.mem.eql(u8, trimmed, "clear")) {
        try stdout.interface.writeAll("\x1b[2J\x1b[H");
        try stdout.interface.flush();
        return .{ .status = .ok };
    }

    const source: diagnostics.Source = if (line.first_line) |first_line|
        .{ .name = PIPED_INPUT_NAME, .text = line.text, .first_line = first_line }
    else
        .{ .name = null, .text = line.text };
    return .{ .status = try runCommand(session, source, stdout, stderr, color) };
}

fn reportFailure(stderr: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!ExitStatus {
    try stderr.print("lish: " ++ format ++ "\n", args);
    try stderr.flush();
    return .runtime_error;
}

/// A failed write is returned (stdout's `err` says why); a command whose own output failed gets no report.
pub fn runCommand(
    session: *session_mod.Session,
    source: diagnostics.Source,
    stdout: *std.Io.File.Writer,
    stderr: *std.Io.Writer,
    color: ReplColor,
) std.Io.Writer.Error!ExitStatus {
    const status = try reportCommand(session, source, stdout, stderr, color);
    try stdout.interface.flush();
    try stderr.flush();
    return status;
}

fn reportCommand(
    session: *session_mod.Session,
    source: diagnostics.Source,
    stdout: *std.Io.File.Writer,
    stderr: *std.Io.Writer,
    color: ReplColor,
) std.Io.Writer.Error!ExitStatus {
    const result = session.execute(source.text) catch |err| switch (err) {
        error.OutOfMemory => return reportFailure(stderr, "out of memory", .{}),
    };
    if (stdout.err != null) return error.WriteFailed;

    try writeProblems(stderr, source, result, color.errors);
    switch (result) {
        .ok => |maybe_value| {
            const value = maybe_value orelse return .ok;
            try writeResultLine(&stdout.interface, value, color.results);
            return .ok;
        },
        .validation_err => return .syntax_error,
        .runtime_err => return .runtime_error,
    }
}

fn writeResultLine(stdout: *std.Io.Writer, value: value_mod.Value, dim: bool) std.Io.Writer.Error!void {
    if (dim) try stdout.writeAll(DIM);
    try writeResult(stdout, value);
    if (dim) try stdout.writeAll(RESET);
    try stdout.writeByte('\n');
}

fn writeTooLong(stderr: *std.Io.Writer, first_line: usize, color: bool) std.Io.Writer.Error!void {
    if (color) try stderr.writeAll(RED);
    try stderr.print("{s}:{d}: command is longer than the {d} MB limit", .{ PIPED_INPUT_NAME, first_line, PIPED_COMMAND_LIMIT_MB });
    if (color) try stderr.writeAll(RESET);
    try stderr.writeByte('\n');
}

const testing = std.testing;

test "piped input and script files share one size limit" {
    try std.testing.expectEqual(process_mod.LISH_FILE_MAX_SIZE, line_editor_mod.PIPED_COMMAND_MAX_LENGTH);
}

test "writeResult renders source style" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeResult(&writer, .{ .string = "hi" });
    try std.testing.expectEqualStrings("=> \"hi\"", writer.buffered());

    const items = [_]?value_mod.Value{ .{ .int = 1 }, .{ .string = "a" }, null };
    var list_buffer: [64]u8 = undefined;
    var list_writer = std.Io.Writer.fixed(&list_buffer);
    try writeResult(&list_writer, .{ .list = &items });
    try std.testing.expectEqualStrings("=> [1 \"a\" $none]", list_writer.buffered());
}

fn sharedForTest(memory: Allocator) !*exec_mod.Registry {
    const shared = try memory.create(exec_mod.Registry);
    shared.* = exec_mod.Registry.init(memory);
    try registerCoreAndStdlib(shared, memory);
    shared.freeze();
    return shared;
}

test "applyConfig sets indent-width, history-size, and prompt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (indent-width 2) (history-size 500) (prompt \"# \")", arena.allocator()));

    try testing.expectEqual(@as(usize, 2), config.indent_width);
    try testing.expectEqual(@as(usize, 500), config.history_size);
    try testing.expectEqualStrings("# ", config.prompt.?);
}

test "applyConfig applies the shipped starter config (comments + multiline)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, STARTER_CONFIG, arena.allocator()));

    try testing.expectEqual(@as(usize, 4), config.indent_width);
    try testing.expectEqual(@as(usize, 1000), config.history_size);
    try testing.expectEqualStrings("> ", config.prompt.?);
}

fn expectApplied(result: process_mod.ProcessResult) !void {
    switch (result) {
        .ok => {},
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    }
}

test "applyConfig reports a failing setting with where it is, keeping the settings before it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    const text = "\n\nproc (prompt \"# \") (indent-width 0) (history-size 9)";
    switch (try applyConfig(try sharedForTest(arena.allocator()), &config, text, arena.allocator())) {
        .runtime_err => |problem| {
            try testing.expectEqualStrings("'indent-width' expects a positive integer, got 0", problem.message);
            const position = problem.position orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("(indent-width 0)", text[position.start..position.end]);
        },
        .ok, .validation_err => return error.TestUnexpectedResult,
    }
    try testing.expectEqualStrings("# ", config.prompt.?);
    try testing.expectEqual(@as(usize, 4), config.indent_width);
    try testing.expectEqual(@as(usize, 256), config.history_size);
}

test "applyConfig reports a syntax error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    switch (try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (indent-width 2", arena.allocator())) {
        .validation_err => |errors| try testing.expectEqualStrings("Missing closing parenthesis", errors[0].message),
        .ok, .runtime_err => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, 4), config.indent_width);
}

test "applyConfig turns settings off with $off and keeps applying the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (highlight $off) (autopair-insert $off) (fuel 500) (fuel $off) (indent-width 2)", arena.allocator()));

    try testing.expect(!config.highlight);
    try testing.expect(!config.autopair_insert);
    try testing.expect(config.bounds.fuel == null);
    try testing.expectEqual(@as(usize, 2), config.indent_width);
}

test "applyConfig turns a setting back on with $on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (bracket-expand $off) (bracket-expand $on)", arena.allocator()));
    try testing.expect(config.bracket_expand);
}

test "applyConfig turns a setting on with no argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (highlight $off) (highlight)", arena.allocator()));
    try testing.expect(config.highlight);
}

test "applyConfig rejects a zero limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    switch (try applyConfig(try sharedForTest(arena.allocator()), &config, "proc (fuel 0)", arena.allocator())) {
        .runtime_err => |problem| try testing.expectEqualStrings("'fuel' expects a positive integer, got 0", problem.message),
        .ok, .validation_err => return error.TestUnexpectedResult,
    }
}

test "applyConfig sets max-evaluation-bytes, and max-eval-bytes is no setting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config, "max-evaluation-bytes 65536", arena.allocator()));
    try testing.expectEqual(@as(?usize, 65536), config.bounds.max_evaluation_bytes);

    switch (try applyConfig(try sharedForTest(arena.allocator()), &config, "max-eval-bytes 65536", arena.allocator())) {
        .runtime_err => |problem| try testing.expectEqualStrings("Unknown operation or macro: 'max-eval-bytes'", problem.message),
        .ok, .validation_err => return error.TestUnexpectedResult,
    }
}

test "applyConfig applies the docs/repl.md example" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    try expectApplied(try applyConfig(try sharedForTest(arena.allocator()), &config,
        \\proc
        \\    (autopair-insert $off)
        \\    (autopair-delete $off)
        \\    (macros '~/.config/lish/macros')
        \\    (max-call-depth 512)
        \\    (fuel 100000)
        \\    (max-list-length 100000)
        \\    (max-string-length 65536)
    , arena.allocator()));

    try testing.expect(!config.autopair_insert);
    try testing.expect(!config.autopair_delete);
    try testing.expectEqual(@as(usize, 1), config.macro_directories.items.len);
    try testing.expectEqual(@as(usize, 512), config.bounds.max_call_depth);
    try testing.expectEqual(@as(?usize, 100000), config.bounds.fuel);
    try testing.expectEqual(@as(?usize, 100000), config.bounds.max_list_length);
    try testing.expectEqual(@as(?usize, 65536), config.bounds.max_string_length);
}

test "applyConfig: a config with no expression is a syntax error, like any lish file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = ReplConfig.init(arena.allocator());

    for ([_][]const u8{ "", "   \n  ", "## only a comment\n" }) |text| {
        switch (try applyConfig(try sharedForTest(arena.allocator()), &config, text, arena.allocator())) {
            .validation_err => {},
            .ok, .runtime_err => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(usize, 4), config.indent_width);
}

fn environForTest(allocator: Allocator, config_home: []const u8) !std.process.Environ {
    const entries = try allocator.allocSentinel(?[*:0]const u8, 1, null);
    entries[0] = try std.fmt.allocPrintSentinel(allocator, "XDG_CONFIG_HOME={s}", .{config_home}, 0);
    return .{ .block = .{ .slice = entries } };
}

test "loadConfig: no file is absent, a folder in its place is unreadable, a file runs" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const config_home = try std.Io.Dir.path.join(memory, &.{ ".zig-cache", "tmp", temporary.sub_path[0..] });
    const environ = try environForTest(memory, config_home);
    var config = ReplConfig.init(memory);

    try testing.expectEqual(ConfigLoad.absent, try loadConfig(io, environ, try sharedForTest(memory), &config, memory));

    try temporary.dir.createDirPath(io, "lish/config.lish");
    switch (try loadConfig(io, environ, try sharedForTest(memory), &config, memory)) {
        .unreadable => |unreadable| try testing.expectEqual(error.IsDir, unreadable.reason),
        .absent, .ran => return error.TestUnexpectedResult,
    }

    try temporary.dir.deleteDir(io, "lish/config.lish");
    try temporary.dir.writeFile(io, .{ .sub_path = "lish/config.lish", .data = "indent-width 2" });
    switch (try loadConfig(io, environ, try sharedForTest(memory), &config, memory)) {
        .ran => |ran| {
            try expectApplied(ran.result);
            try testing.expectEqualStrings("indent-width 2", ran.text);
        },
        .absent, .unreadable => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, 2), config.indent_width);
}

test "loadConfig: a config of exactly its size limit runs, and one byte more is unreadable" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const config_home = try std.Io.Dir.path.join(memory, &.{ ".zig-cache", "tmp", temporary.sub_path[0..] });
    const environ = try environForTest(memory, config_home);
    var config = ReplConfig.init(memory);

    // A setting padded with spaces, so a config that runs was read whole.
    const setting = "indent-width 2";
    const padded = try memory.alloc(u8, CONFIG_FILE_MAX_SIZE + 1);
    @memset(padded, ' ');
    @memcpy(padded[0..setting.len], setting);
    try temporary.dir.createDirPath(io, CONFIG_DIRECTORY_NAME);
    try temporary.dir.writeFile(io, .{ .sub_path = CONFIG_DIRECTORY_NAME ++ "/" ++ CONFIG_FILE_NAME, .data = padded[0..CONFIG_FILE_MAX_SIZE] });
    switch (try loadConfig(io, environ, try sharedForTest(memory), &config, memory)) {
        .ran => |ran| try expectApplied(ran.result),
        .absent, .unreadable => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, 2), config.indent_width);

    try temporary.dir.writeFile(io, .{ .sub_path = CONFIG_DIRECTORY_NAME ++ "/" ++ CONFIG_FILE_NAME, .data = padded });
    switch (try loadConfig(io, environ, try sharedForTest(memory), &config, memory)) {
        .unreadable => |unreadable| try testing.expectEqual(error.StreamTooLong, unreadable.reason),
        .absent, .ran => return error.TestUnexpectedResult,
    }
}

test "expandHome: only a leading ~ or ~/ becomes the home folder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    try testing.expectEqualStrings("/home/someone", try expandHome(memory, "~", "/home/someone"));
    try testing.expectEqualStrings("/home/someone/macros", try expandHome(memory, "~/macros", "/home/someone"));
    try testing.expectEqualStrings("a~b", try expandHome(memory, "a~b", "/home/someone"));
    try testing.expectEqualStrings("macros/~old", try expandHome(memory, "macros/~old", "/home/someone"));
    try testing.expectEqualStrings("~other/macros", try expandHome(memory, "~other/macros", "/home/someone"));
    try testing.expectEqualStrings("~/macros", try expandHome(memory, "~/macros", null));
}

const CommandRun = struct {
    status: ExitStatus,
    out: []const u8,
    err: []const u8,
};

fn runForTest(allocator: Allocator, source: diagnostics.Source, color: ReplColor) !CommandRun {
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const out_file = try temporary.dir.createFile(io, "out", .{});
    defer out_file.close(io);
    var out_buffer: [4096]u8 = undefined;
    var out = out_file.writerStreaming(io, &out_buffer);

    var session = try session_mod.Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins_mod.registerAll} },
        .stdout = &out.interface,
    });
    defer session.deinit();

    var err: std.Io.Writer.Allocating = .init(allocator);
    const status = try runCommand(&session, source, &out, &err.writer, color);
    const written = try temporary.dir.readFileAlloc(io, "out", allocator, .unlimited);
    return .{ .status = status, .out = written, .err = err.written() };
}

const no_color: ReplColor = .{ .errors = false, .results = false };

test "runCommand: each command's output is on the screen, in order, as soon as the command finishes" {
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const screen = try temporary.dir.createFile(io, "screen", .{});
    defer screen.close(io);

    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_writer = screen.writerStreaming(io, &stdout_buffer);
    var stderr_writer = screen.writerStreaming(io, &stderr_buffer);

    var session = try session_mod.Session.init(testing.allocator, .{
        .io = io,
        .registry = .{ .build = &.{&builtins_mod.registerAll} },
        .stdout = &stdout_writer.interface,
        .stderr = &stderr_writer.interface,
    });
    defer session.deinit();

    var contents_buffer: [1024]u8 = undefined;
    var shown: usize = 0;
    const steps = [_]struct { command: []const u8, adds: []const u8, exactly: bool }{
        .{ .command = "say \"a\"", .adds = "a\n", .exactly = true },
        .{ .command = "nosuchop 1", .adds = "Unknown operation or macro: 'nosuchop'", .exactly = false },
        .{ .command = "+ 1 1", .adds = "=> 2\n", .exactly = true },
    };
    for (steps) |step| {
        _ = try runCommand(&session, .{ .name = null, .text = step.command }, &stdout_writer, &stderr_writer.interface, no_color);
        const contents = try temporary.dir.readFile(io, "screen", &contents_buffer);
        const added = contents[shown..];
        if (step.exactly) try testing.expectEqualStrings(step.adds, added) else try testing.expect(std.mem.indexOf(u8, added, step.adds) != null);
        shown = contents.len;
    }
}

test "runCommand: a result is plain, or dim only when results get colour" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const plain = try runForTest(arena.allocator(), .{ .name = null, .text = "+ 1 2" }, no_color);
    try std.testing.expectEqual(ExitStatus.ok, plain.status);
    try std.testing.expectEqualStrings("=> 3\n", plain.out);

    const dim = try runForTest(arena.allocator(), .{ .name = null, .text = "+ 1 2" }, .{ .errors = false, .results = true });
    try std.testing.expectEqualStrings(DIM ++ "=> 3" ++ RESET ++ "\n", dim.out);
}

test "runCommand: an error typed at the prompt has no file name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const run = try runForTest(arena.allocator(), .{ .name = null, .text = "nosuchop 1" }, no_color);
    try std.testing.expectEqual(ExitStatus.runtime_error, run.status);
    try std.testing.expectEqualStrings(
        \\1:1: Unknown operation or macro: 'nosuchop'
        \\  nosuchop 1
        \\  ^^^^^^^^^^
        \\
    , run.err);
}

test "runCommand: piped input names <stdin> and counts lines from the start of the input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const run = try runForTest(arena.allocator(), .{ .name = "<stdin>", .text = "say (+ 1]", .first_line = 2 }, no_color);
    try std.testing.expectEqual(ExitStatus.syntax_error, run.status);
    try std.testing.expectEqualStrings(
        \\<stdin>:2:5: Missing closing parenthesis
        \\  say (+ 1]
        \\      ^
        \\<stdin>:2:9: Unexpected closing bracket
        \\  say (+ 1]
        \\          ^
        \\
    , run.err);
}

fn openFullDevice(io: std.Io) !std.Io.File {
    return std.Io.Dir.cwd().openFile(io, "/dev/full", .{ .mode = .write_only });
}

test "runCommand: output that can't be written ends the command with WriteFailed and no report" {
    const io = testing.io;
    const full = try openFullDevice(io);
    defer full.close(io);
    var out_buffer: [64]u8 = undefined;
    var out = full.writerStreaming(io, &out_buffer);

    var session = try session_mod.Session.init(testing.allocator, .{
        .io = io,
        .registry = .{ .build = &.{&builtins_mod.registerAll} },
        .stdout = &out.interface,
    });
    defer session.deinit();

    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectError(error.WriteFailed, runCommand(&session, .{ .name = null, .text = "say \"x\"" }, &out, &err.writer, no_color));
    try testing.expectEqualStrings("", err.written());

    var result_out = full.writerStreaming(io, &out_buffer);
    try testing.expectError(error.WriteFailed, runCommand(&session, .{ .name = null, .text = "+ 1 1" }, &result_out, &err.writer, no_color));
    try testing.expectEqualStrings("", err.written());
}

test "runCommand: a problem report that can't be written ends the command with WriteFailed" {
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const out_file = try temporary.dir.createFile(io, "out", .{});
    defer out_file.close(io);
    var out_buffer: [64]u8 = undefined;
    var out = out_file.writerStreaming(io, &out_buffer);

    var session = try session_mod.Session.init(testing.allocator, .{
        .io = io,
        .registry = .{ .build = &.{&builtins_mod.registerAll} },
        .stdout = &out.interface,
    });
    defer session.deinit();

    var dead_stderr = std.Io.Writer.fixed(&.{});
    try testing.expectError(error.WriteFailed, runCommand(&session, .{ .name = null, .text = "nosuchop 1" }, &out, &dead_stderr, no_color));
}

test "runLine: blank lines keep the last status, exit and quit end the REPL, clear and commands report failed writes" {
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const out_file = try temporary.dir.createFile(io, "out", .{});
    defer out_file.close(io);
    var out_buffer: [64]u8 = undefined;
    var out = out_file.writerStreaming(io, &out_buffer);

    var session = try session_mod.Session.init(testing.allocator, .{
        .io = io,
        .registry = .{ .build = &.{&builtins_mod.registerAll} },
        .stdout = &out.interface,
    });
    defer session.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();

    try testing.expectEqual(LineOutcome{ .status = .syntax_error }, try runLine(&session, .{ .text = "  \t" }, .syntax_error, &out, &err.writer, no_color));
    try testing.expectEqual(LineOutcome.quit, try runLine(&session, .{ .text = " exit " }, .ok, &out, &err.writer, no_color));
    try testing.expectEqual(LineOutcome.quit, try runLine(&session, .{ .text = "quit" }, .ok, &out, &err.writer, no_color));
    try testing.expectEqual(LineOutcome{ .status = .ok }, try runLine(&session, .{ .text = "clear" }, .runtime_error, &out, &err.writer, no_color));
    try testing.expectEqual(LineOutcome{ .status = .runtime_error }, try runLine(&session, .{ .text = "nosuchop 1" }, .ok, &out, &err.writer, no_color));

    const full = try openFullDevice(io);
    defer full.close(io);
    var full_out = full.writerStreaming(io, &out_buffer);
    try testing.expectError(error.WriteFailed, runLine(&session, .{ .text = "clear" }, .ok, &full_out, &err.writer, no_color));
}

test "config ops say what they got" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "highlight 1 2", .message = "'highlight' expects 0 or 1 arguments, got 2" },
        .{ .source = "max-list-length -3", .message = "'max-list-length' expects a positive integer, got -3" },
        .{ .source = "fuel \"lots\"", .message = "'fuel' expects an integer or $off, got string" },
        .{ .source = "max-call-depth 0", .message = "'max-call-depth' expects a positive integer, got 0" },
        .{ .source = "indent-width 0", .message = "'indent-width' expects a positive integer, got 0" },
        .{ .source = "history-size -1", .message = "'history-size' expects a positive integer, got -1" },
    };
    for (cases) |case| {
        var config = ReplConfig.init(memory);
        switch (try applyConfig(try sharedForTest(memory), &config, case.source, memory)) {
            .runtime_err => |problem| try testing.expectEqualStrings(case.message, problem.message),
            .ok, .validation_err => return error.TestUnexpectedResult,
        }
    }
}
