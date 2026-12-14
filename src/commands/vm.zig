const std = @import("std");

const Tokenizer = @import("../Tokenizer.zig");
const common = @import("common.zig");
const heap = common.heap;
const ErrorDetails = common.ErrorDetails;
const Value = common.Value;
const objects = common.objects;
const String = objects.String;
const List = objects.List;
const Interp = common.Interp;
const Shimmerable = common.Shimmerable;
const registerCommand = common.registerCommand;

pub fn vmCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    const Subcommands = enum {
        exists,
        frame,
        hostname,
        level,
        parse,
        source,
        stacktrace,
        type,
    };
    const Parser = objects.SubcommandParser(Subcommands, &.{
        .{ .variant = .exists, .usage = "varName", .min_args = 1, .max_args = 1 },
        .{ .variant = .frame, .usage = "?level?", .min_args = 0, .max_args = 1 },
        .{ .variant = .hostname, .usage = "", .min_args = 0, .max_args = 0 },
        .{ .variant = .level, .usage = "?levelNum?", .min_args = 0, .max_args = 1 },
        .{ .variant = .parse, .usage = "parseType buffer", .min_args = 2, .max_args = 2 },
        .{ .variant = .source, .usage = "script ?fileName line column?", .min_args = 1, .max_args = 4 },
        .{ .variant = .stacktrace, .usage = "", .min_args = 0, .max_args = 0 },
        .{ .variant = .type, .usage = "object", .min_args = 1, .max_args = 1 },
    });

    var det: ErrorDetails = undefined;
    const subcommand: Subcommands = try interp.wrapError(&det, Parser.parse(&det, args));

    switch (subcommand) {
        .exists => {
            const value = try interp.getVariableTakingRef(&args[2]);
            defer if (value) |val| val.dropReference();
            interp.setResultBoolean(value != null);
        },
        .source => {
            const script = &args[2];
            if (args.len == 3) {
                if (script.current().asType(objects.Source)) |source| {
                    const file_name = source.info.file_name.orEmpty();
                    const line = objects.Integer.new(source.info.line);
                    const column = objects.Integer.new(source.info.column);
                    const list = try objects.List.new(&.{ file_name, line, column });
                    interp.setResultOwning(list.asHead().asValue());
                } else {
                    const list = try objects.List.new(&.{ heap.interned_empty_string, Value.newInt(1), Value.newInt(1) });
                    interp.setResultOwning(list.asHead().asValue());
                }
            } else if (args.len == 6) {
                const line = try interp.getInteger(&args[4]);
                if (line < 1) return interp.setErrorInterned("line number must be >= 1");
                const line_narrowed = std.math.cast(u32, line) orelse return interp.integerOverflowError(i64, line);
                const column = try interp.getInteger(&args[5]);
                if (column < 1) return interp.setErrorInterned("column number must be >= 1");
                const column_narrowed = std.math.cast(u32, column) orelse return interp.integerOverflowError(i64, column);

                const source = try objects.Source.new(
                    try args[2].current().getString(),
                    .{
                        .file_name = args[3].current().asOptional(),
                        .line = line_narrowed,
                        .column = column_narrowed,
                    },
                );
                interp.setResultOwning(source.asHead().asValue());
            } else {
                try interp.setResultFormatted("wrong # args: should be \"{s} {s} {s}\"", .{
                    try args[0].current().getString(),
                    try args[1].current().getString(),
                    Parser.EnumToSubcommand.get(.source).usage,
                });
                return error.EvalError;
            }
        },
        .frame => {
            const bad_level_err = heap.InternedString.newValue("bad level");
            const current_frame = interp.callFrameIdx();
            const current_level: i64 = interp.call_frames.items[current_frame].level;

            if (args.len == 2) {
                interp.setResultInteger(current_level + 1);
                return;
            }

            const level = try interp.getInteger(&args[2]);
            // Less than 0 means `level` is a relative level.
            const target_level = if (level < 0) current_level + level else level;
            if (target_level < 0 or target_level > current_level) return interp.setError(bad_level_err);

            const levels_up: u32 = @intCast(current_level - target_level);
            const target_frame = try interp.wrapError(&det, interp.getRelativeCallFrame(&det, current_frame, levels_up));

            // Find the topmost eval frame for the target call frame. We start at
            // `eval_frames.items.len` since by design, the current eval frame is
            // always the top one.
            var target_eval_frame: ?*Interp.EvalFrame = null;
            var i = interp.eval_frames.items.len;
            while (i > 0) {
                i -= 1;
                const eval_frame = &interp.eval_frames.items[i];
                if (eval_frame.call_frame == target_frame) {
                    target_eval_frame = eval_frame;
                    break;
                }
            }
            const eval_frame = target_eval_frame orelse return interp.setError(bad_level_err);

            const result_dict = try objects.Dictionary.newWithCapacity(&.{}, 10);
            errdefer result_dict.asHead().dropReference();
            try result_dict.put(heap.InternedString.newValue("type"), heap.InternedString.newValue("source"));
            try result_dict.put(heap.InternedString.newValue("line"), objects.Integer.new(eval_frame.source_info.line));
            try result_dict.put(heap.InternedString.newValue("column"), objects.Integer.new(eval_frame.source_info.column));
            try result_dict.put(heap.InternedString.newValue("file"), eval_frame.source_info.file_name.orEmpty());

            const rel_level = objects.Integer.new(levels_up);
            try result_dict.put(heap.InternedString.newValue("level"), rel_level);

            interp.setResultOwning(result_dict.asHead().asValue());
        },
        .level => {
            const current_frame = interp.callFrameIdx();
            const current_level = @as(i64, interp.call_frames.items[current_frame].level);

            if (args.len == 2) {
                interp.setResultInteger(current_level);
                return;
            }

            const level = try interp.getInteger(&args[2]);
            const target_level = if (level == 0) current_level else if (level > 0) level else current_level + level;
            if (target_level < 1 or target_level > current_level) {
                return interp.setError(heap.InternedString.newValue("bad level"));
            }

            const levels_up: u32 = @intCast(current_level - target_level);
            const target_frame = try interp.wrapError(&det, interp.getRelativeCallFrame(&det, current_frame, levels_up));

            const frame_args = interp.call_frames.items[target_frame].args;
            const list = try objects.List.newFromShimmerables(frame_args);
            interp.setResultOwning(list.asHead().asValue());
        },
        .hostname => {
            var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
            const name = std.posix.gethostname(&buf) catch |err| {
                try interp.setResultFormatted("could not get hostname: {s}", .{@errorName(err)});
                return error.EvalError;
            };
            try interp.setResultString(name);
        },
        .type => {
            if (args[1].current().asPtr()) |obj| {
                try interp.setResultString(std.mem.span(obj.vtable.name));
            } else {
                try interp.setResultString(@tagName(args[1].current().raw.common.tag));
            }
        },
        .parse => {
            const ParseType = enum {
                command,
                variable,
            };
            const EnumParser = objects.EnumConstructor(ParseType, false);
            const parse_type = try interp.wrapError(&det, EnumParser.get(&det, &args[2]));

            const buffer = try args[3].getString();
            if (buffer.len < 1) return interp.setErrorInterned("empty buffer");

            var tokenizer = Tokenizer.init(buffer, 1, 1);
            switch (parse_type) {
                .command => {
                    if (buffer[0] != '[') return interp.setErrorInterned("must start with [");
                    const token = tokenizer.nextCommandToken() catch |err| {
                        try interp.setResultStringOwning(try Tokenizer.convertTokenizerError(heap.global_gpa, err));
                        return error.EvalError;
                    };

                    const token_value = try String.newValue(buffer[token.loc.start..token.loc.end]);
                    defer token_value.dropReference();
                    const advance_by = Value.newInt(tokenizer.index);

                    const return_list = try List.new(&.{ token_value, advance_by });
                    interp.setResultOwning(return_list.asHead().asValue());
                },
                .variable => {
                    if (buffer[0] != '$') return interp.setErrorInterned("must start with $");
                    const token = tokenizer.nextVariableToken() catch |err| {
                        try interp.setResultStringOwning(try Tokenizer.convertTokenizerError(heap.global_gpa, err));
                        return error.EvalError;
                    };

                    const token_value = try String.newValue(buffer[token.loc.start..token.loc.end]);
                    defer token_value.dropReference();
                    const advance_by = Value.newInt(tokenizer.index);

                    const return_list = try List.new(&.{ token_value, advance_by });
                    interp.setResultOwning(return_list.asHead().asValue());
                },
            }
        },
        .stacktrace => {
            const trace = try interp.buildErrorStack();
            interp.setResultOwning(trace);
        },
    }
}

pub fn registerCommands(interp: *Interp) !void {
    try registerCommand(interp, "vm", vmCmd, "subcommand ?arg ...?", 1, null);
}

const testing = std.testing;
const memutil = common.memutil;

fn testInfoLevel(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("0", "vm level");
    try interp.testExpectScriptError(error.EvalError, "bad level", "vm level 0");
    try interp.testExpectScriptError(error.EvalError, "bad level", "vm level -1");
    try interp.testExpectScriptError(error.EvalError, "bad level", "vm level 1");

    try interp.testExpectScriptResult("f a b",
        \\ fn f {a b} { return [vm level 1] }
        \\ f a b
    );
    try interp.testExpectScriptResult("f a b",
        \\ fn f {a b} { return [vm level 0] }
        \\ f a b
    );

    // `g`'s frame (level 2) can see its own invocation (0 or 2), and its
    // caller `f`'s invocation via either an absolute (1) or relative (-1) level.
    try interp.testExpectScriptResult("g c/f a b/f a b",
        \\ fn g {x} { return "[vm level 2]/[vm level -1]/[vm level 1]" }
        \\ fn f {a b} { g c }
        \\ f a b
    );

    try interp.testExpectScriptError(error.EvalError, "bad level",
        \\ fn g {x} { vm level 3 }
        \\ fn f {a b} { g c }
        \\ f a b
    );
    try interp.testExpectScriptError(error.EvalError, "bad level",
        \\ fn g {x} { vm level -3 }
        \\ fn f {a b} { g c }
        \\ f a b
    );
}

test "vm level" {
    try memutil.checkAllocationFailures(.exhaustive, testInfoLevel, .{});
}

fn testVmSource(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Non-source value reports empty filename and 1:1.
    try interp.testExpectScriptResult("{} 1 1", "vm source [string cat pl ain]");

    // A script literal carries its column from parsing (`plain` starts at col 12).
    try interp.testExpectScriptResult("{} 1 12", "vm source {plain}");

    // Explicit fileName, line, column are stored and round-tripped.
    try interp.testExpectScriptResult("foo.tcl 7 12", "vm source [vm source {hello} foo.tcl 7 12]");

    // Parsed list items inherit offset column numbers from a Source.
    try interp.testExpectScriptResult("foo.tcl 7 15",
        \\ set s [vm source {aa bb} foo.tcl 7 12]
        \\ vm source [lindex $s 1]
    );

    // Invalid arity and out-of-range line/column numbers.
    try interp.testExpectScriptError(
        error.EvalError,
        "wrong # args: should be \"vm source script ?fileName line column?\"",
        "vm source {hello} foo.tcl",
    );
    try interp.testExpectScriptError(
        error.EvalError,
        "wrong # args: should be \"vm source script ?fileName line column?\"",
        "vm source {hello} foo.tcl 7",
    );
    try interp.testExpectScriptError(error.EvalError, "line number must be >= 1", "vm source {hello} foo.tcl 0 1");
    try interp.testExpectScriptError(error.EvalError, "column number must be >= 1", "vm source {hello} foo.tcl 1 0");
}

test "vm source" {
    try memutil.checkAllocationFailures(.exhaustive, testVmSource, .{});
}
