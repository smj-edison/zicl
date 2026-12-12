const std = @import("std");
const testing = std.testing;
const options = @import("options");

const Tokenizer = @import("../Tokenizer.zig");
const evaltypes = @import("../evaltypes.zig");
const common = @import("common.zig");
const heap = common.heap;
const Object = heap.Object;
const ErrorDetails = common.ErrorDetails;
const Value = common.Value;
const objects = common.objects;
const List = objects.List;
const Interp = common.Interp;
const Shimmerable = common.Shimmerable;
const registerCommand = common.registerCommand;
const memutil = common.memutil;

pub fn exprCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    const result = try interp.evalExpression(args[1].current());
    interp.setResultOwning(result);
}

pub fn substCmd(interp: *Interp, args: []Shimmerable) !void {
    var flags: Tokenizer.SubstFlags = .{
        .command_subst = true,
        .variable_subst = true,
        .escape_subst = true,
    };

    for (1..(args.len - 1)) |arg_index| {
        if (try args[arg_index].current().equalsString("-nocommands")) {
            flags.command_subst = false;
        } else if (try args[arg_index].current().equalsString("-novariables")) {
            flags.variable_subst = false;
        } else if (try args[arg_index].current().equalsString("-nobackslashes")) {
            flags.escape_subst = false;
        } else {
            try interp.setResultFormatted(
                "bad option \"{s}\": must be -nocommands, -novariables, or -nobackslashes",
                .{try args[arg_index].current().getString()},
            );
            return error.EvalError;
        }
    }

    const to_substitute = &args[args.len - 1];
    interp.setResultOwning(try interp.evalSubstitution(to_substitute.current(), flags));
}

/// [uplevel]
pub fn uplevelCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    if (args.len < 2) return error.WrongUsage;

    var script_start: usize = 1;
    var levels_up: u32 = 1;

    const first_str = try args[1].current().getString();
    if (first_str.len > 0 and (first_str[0] >= '0' and first_str[0] <= '9')) {
        if (interp.getInteger(&args[1])) |level| {
            if (level >= 0) {
                levels_up = @intCast(level);
                script_start = 2;
            } else {
                try interp.setResultString("bad level");
                return error.EvalError;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try interp.setResultString("bad level");
                return error.EvalError;
            },
        }
    }

    if (args.len - script_start < 1) return error.WrongUsage;

    const current_frame = interp.callFrameIdx();
    var det: ErrorDetails = undefined;
    const target_frame = try interp.wrapError(&det, interp.getRelativeCallFrame(&det, current_frame, levels_up));

    const script = if (args.len - script_start == 1)
        args[script_start].current().takeReference()
    else
        (try objects.List.newFromShimmerables(args[script_start..])).asHead().asValue();
    defer script.dropReference();

    return interp.evalValueInFrame(target_frame, script, null);
}

pub fn evalCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    if (args.len == 2) {
        try interp.evalValue(args[1].current());
    } else {
        const new = try objects.List.newFromShimmerables(args[1..]);
        defer new.asHead().dropReference();
        try interp.evalValue(new.asHead().asValue());
    }
}

/// [apply]
pub fn applyCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    var command = interp.getCommandFromValue(&args[1], false) catch |err| switch (err) {
        error.CommandNotFound => return error.EvalError, // Message already set.
        else => return Interp.narrowError(err),
    };
    defer command.deinit();

    // args[1..] puts the lambda in the name slot (index 0) that callClosure
    // expects, with the actual arguments starting at index 1.
    try interp.invokeCommand(&command, args[1..], null);
}

pub fn applymethodCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    var command = interp.getCommandFromValue(&args[1], true) catch |err| switch (err) {
        error.CommandNotFound => return error.EvalError, // Message already set.
        else => return Interp.narrowError(err),
    };
    defer command.deinit();

    const valid = switch (command) {
        .closure => |closure| closure.closure.content.is_method,
        .letrec => |letrec| letrec.closure.closure.content.is_method,
        .command => false,
    };
    if (!valid) {
        try interp.setResultString("[applymethod] called with a function");
        return error.EvalError;
    }

    var new_self: heap.OptionalValue = .none;
    defer new_self.dropReference();
    try interp.invokeCommand(&command, args[1..], &new_self);
    const method_result = interp.result;

    interp.setResultOwning((try objects.List.new(&.{ new_self.asValue().?, method_result })).asHead().asValue());
}

pub fn letrecCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    const Subcommands = enum { select, new };
    const Parser = objects.SubcommandParser(Subcommands, &.{
        .{ .variant = .select, .usage = "scope function", .min_args = 2, .max_args = 2 },
        .{ .variant = .new, .usage = "scope", .min_args = 1, .max_args = 1 },
    });

    var det: ErrorDetails = undefined;
    const subcommand: Subcommands = try interp.wrapError(&det, Parser.parse(&det, args));

    _ = try interp.getDict(&args[2]);
    const scope_mut = args[2].current().asType(objects.Dictionary).?;
    scope_mut.asHead().makeCrossthread();

    switch (subcommand) {
        .select => {
            const letrec = try interp.wrapError(&det, evaltypes.Letrec.new(&det, scope_mut, args[3].current()));
            interp.setResultOwning(letrec.asHead().asValue());
        },
        .new => {
            // A dumb wrapper: it wraps every key in `scope`, whether it holds a
            // function or plain data, since it has no way to tell the two apart.
            const result = try objects.Dictionary.newWithCapacity(&.{}, scope_mut.items.len);
            errdefer result.asHead().dropReference();

            var iter = scope_mut.table.iterator();
            while (iter.next()) |pair| {
                if (try pair.key_ptr.equals(objects.interned_tilde_parent)) continue;
                const letrec_entry = try interp.wrapError(&det, evaltypes.Letrec.new(&det, scope_mut, pair.key_ptr.*));
                defer letrec_entry.asHead().dropReference();
                try result.put(pair.key_ptr.*, letrec_entry.asHead().asValue());
            }

            interp.setResultOwning(result.asHead().asValue());
        },
    }
}

pub fn tailcallCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    if (interp.callFrameIdx() == 0) {
        try interp.setResultString("tailcall can only be called from a proc or lambda");
        return error.EvalError;
    } else if (args.len < 2) {
        try interp.setResultString("no function provided");
        return error.EvalError;
    }

    // Method calling requires writing back `self`, but by returning error.Tailcall,
    // the call frame would be destroyed, deleting `self`. Hence, no [tailcall]
    // within a method.
    if (interp.callFrame().signature.is_method) {
        try interp.setResultString("tailcall cannot be used from within a method");
        return error.EvalError;
    }

    // We need to resolve the command now, since we get it from the current scope.
    {
        // Run this in a block, so when we later return error.Tailcall, we don't
        // trigger the `errdefer command.deinit();`.
        var command = interp.getCommand(interp.callFrameIdx(), &args[1], false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.EvalError,
        };
        errdefer command.deinit();

        const tailcall_args = try heap.global_gpa.alloc(Shimmerable, args.len - 1);
        for (args[1..], 0..) |*arg, i| {
            tailcall_args[i] = .{ .original = arg.current().takeReference() };
        }

        if (interp.pending_tailcall) |*prev| prev.deinit();
        interp.pending_tailcall = .{ .args = tailcall_args, .command = command };
    }

    return error.Tailcall;
}

/// `closureHelper` is a helper function that implements [fn] and [method] logic. This function
/// parses the closure, captures the scope, and (if provided) sets the function name in the local
/// scope.
fn closureHelper(interp: *Interp, args: []Shimmerable, mode: enum { function, method }) Interp.Error!void {
    const fn_name: ?*Shimmerable, const arglist, const body = blk: {
        if (args.len == 4) {
            break :blk .{ &args[1], &args[2], args[3] };
        } else {
            break :blk .{ null, &args[1], args[2] };
        }
    };

    const new_closure = blk: {
        // Shimmer to list via the interp helper, which handles the case where
        // the handle can't be shimmered in place.
        var det: ErrorDetails = undefined;
        const args_as_list = try interp.wrapError(&det, objects.List.shimmerFrom(&det, arglist));
        var parsed_args: evaltypes.Closure.ParsedArgList = try interp.wrapError(&det, evaltypes.Closure.parseArgList(&det, args_as_list));
        defer parsed_args.deinit();

        // Capture the current scope.
        const scope: *objects.Dictionary = try Interp.narrowToEvalError(interp.captureCurrentScope());
        errdefer scope.asHead().dropReference();
        // As well as reference it.

        const closure_obj = try Object.newObject(evaltypes.Closure);
        errdefer closure_obj.head.freeBacking();
        const closure_content = try heap.global_gpa.create(evaltypes.Closure.Content);
        errdefer heap.global_gpa.destroy(closure_content);
        const arg_names = try objects.List.new(parsed_args.arg_names);
        errdefer arg_names.asHead().dropReference();
        const optional_values =
            if (parsed_args.optional_values.len > 0) try objects.List.new(parsed_args.optional_values) else null;
        errdefer comptime unreachable; // We now take ownership of everything.

        // This makes sure the values never shimmer away from their current representations.
        arg_names.asHead().makeCrossthread();
        scope.asHead().makeCrossthread();
        if (optional_values) |val| val.asHead().makeCrossthread();

        closure_content.* = .{
            .arg_names = arg_names,
            .body = body.current().takeReference(),
            .name = if (fn_name) |val| val.current().takeReference().asOptional() else .none,
            .scope = scope,
            .required_arity = parsed_args.required_arity,
            .optional_arity = parsed_args.optional_values.len,
            .optional_values = optional_values,
            .has_args_parameter = parsed_args.has_args_parameter,
            .is_method = mode == .method,
            .closure_id = .next(),
        };

        closure_obj.body.content = closure_content;
        break :blk closure_obj.head;
    };
    defer new_closure.dropReference();

    if (fn_name) |val| {
        try interp.setVariable(val, new_closure.asValue());
        interp.setResult(new_closure.asValue());
    } else {
        interp.setResult(new_closure.asValue());
    }
}

pub fn fnCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    return closureHelper(interp, args, .function);
}

pub fn methodCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    return closureHelper(interp, args, .method);
}

pub fn sourceCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    try interp.evalFile(try args[1].current().getString());
}

/// [import] -- reads `fileName` and runs it as a module: it gets a call
/// frame of its own (no access to the caller's locals), and the result is a
/// dict of whatever it bound at its own top level (its `set`/`fn`
/// definitions), not its return value. Pair with [dict assign] to pull
/// specific names into the current scope.
pub fn importCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    const module = try interp.evalFileAsModule(try args[1].current().getString());
    interp.setResultOwning(module.asHead().asValue());
}

pub fn registerSafeCommands(interp: *Interp) !void {
    try registerCommand(interp, "apply", applyCmd, "fn ?arg ...?", 1, null);
    try registerCommand(interp, "applymethod", applymethodCmd, "self method ?arg ...?", 1, null);
    try registerCommand(interp, "eval", evalCmd, "arg ?arg ...?", 1, null);
    try registerCommand(interp, "expr", exprCmd, "expression", 1, 1);
    try registerCommand(interp, "fn", fnCmd, "?name? argList body", 2, 3);
    try registerCommand(interp, "letrec", letrecCmd, "subcommand ?arg ...?", 1, null);
    try registerCommand(interp, "method", methodCmd, "?name? argList body", 2, 3);
    try registerCommand(interp, "subst", substCmd, "?options? string", 1, 4);
    try registerCommand(interp, "tailcall", tailcallCmd, "command ?arg ...?", 1, null);
    try registerCommand(interp, "uplevel", uplevelCmd, "?level? script ?arg ...?", 1, null);
}

/// The commands that read files, which a sandboxed interpreter leaves out.
pub fn registerFileCommands(interp: *Interp) !void {
    try registerCommand(interp, "import", importCmd, "fileName", 1, 1);
    try registerCommand(interp, "source", sourceCmd, "fileName", 1, 1);
}

fn testFnNamed(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("30",
        \\ fn add {a b} { + $a $b }
        \\ add 10 20
    );
}

test "fn named" {
    try memutil.checkAllocationFailures(.exhaustive, testFnNamed, .{});
}

fn testFnAnonymous(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("30",
        \\ apply [fn {a b} { + $a $b }] 10 20
    );
}

test "fn anonymous" {
    try memutil.checkAllocationFailures(.exhaustive, testFnAnonymous, .{});
}

fn testFnScopeCapture(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("15",
        \\ set x 10
        \\ fn addx {a} { + $a $x }
        \\ addx 5
    );
}

test "fn scope capture" {
    try memutil.checkAllocationFailures(.exhaustive, testFnScopeCapture, .{});
}

fn testFnNestedClosureScope(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // `bar` is returned from `foo` and captures both `inner` and `outer`.
    try interp.testExpectScriptResult("15",
        \\ set outer 5
        \\ fn foo {} {
        \\   set inner 10
        \\   fn bar {} { + $inner $outer }
        \\   return $bar
        \\ }
        \\ set bar [foo]
        \\ bar
    );
}

test "fn nested closure scope" {
    try memutil.checkAllocationFailures(.exhaustive, testFnNestedClosureScope, .{});
}

fn testFnDeeplyNestedClosure(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Every nesting level adds a `~parent` link, so this fails if capturing a
    // scope drops the link or orders it inconsistently.
    try interp.testExpectScriptResult("111",
        \\ set a 1
        \\ fn one {} {
        \\   set b 10
        \\   fn two {} {
        \\     set c 100
        \\     fn three {} { + $a [+ $b $c] }
        \\     return $three
        \\   }
        \\   return [two]
        \\ }
        \\ set three [one]
        \\ three
    );
}

test "fn deeply nested closure" {
    try memutil.checkAllocationFailures(.exhaustive, testFnDeeplyNestedClosure, .{});
}

fn testFnShadowsCorrectly(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("inner",
        \\ set x outer
        \\ fn shadow {} { set x inner; return $x }
        \\ shadow
    );

    // Shadowing must not disturb the captured scope it shadows.
    try interp.testExpectScriptResult("outer",
        \\ set x outer
        \\ fn shadow {} { set x inner; return $x }
        \\ shadow
        \\ return $x
    );
}

test "fn shadows correctly" {
    try memutil.checkAllocationFailures(.exhaustive, testFnShadowsCorrectly, .{});
}

fn testLetrec(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Self recursion.
    try interp.testExpectScriptResult("55",
        \\ fn scope::fibonacci {n} {
        \\     if {$n <= 1} { return $n }
        \\     return [+ [fibonacci [- $n 1]] [fibonacci [- $n 2]]]
        \\ }
        \\ set fibonacci [letrec select $scope fibonacci]
        \\ fibonacci 10
    );
}

test "letrec" {
    try memutil.checkAllocationFailures(.exhaustive, testLetrec, .{});
}

fn testSharedNameResolvesPerScope(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // `n` is a variable name object shared by both calls, so a lexical lookup
    // cached on it from one closure's scope should not resolve to the other's.
    try interp.testExpectScriptResult("one two",
        \\ fn mk {x} { fn {name} { set $name } }
        \\ set a [mk one]
        \\ set b [mk two]
        \\ set n x
        \\ list [a $n] [b $n]
    );

    // The same closure resolves against its letrec scope only when called
    // through [letrec].
    try interp.testExpectScriptResult("captured letrec captured",
        \\ set x captured
        \\ set scope::x letrec
        \\ fn scope::g {name} { set $name }
        \\ set direct [dict get $scope g]
        \\ set via_letrec [letrec select $scope g]
        \\ set n x
        \\ list [direct $n] [via_letrec $n] [direct $n]
    );
}

test "shared name resolves per scope" {
    try memutil.checkAllocationFailures(.exhaustive, testSharedNameResolvesPerScope, .{});
}

fn testLetrecMutualRecursion(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Mutual recursion: two closures in the same letrec scope calling each other.
    try interp.testExpectScriptResult("true",
        \\ fn scope::is_even {n} {
        \\     if {$n == 0} { return true }
        \\     return [is_odd [- $n 1]]
        \\ }
        \\ fn scope::is_odd {n} {
        \\     if {$n == 0} { return false }
        \\     return [is_even [- $n 1]]
        \\ }
        \\ set is_even [letrec select $scope is_even]
        \\ is_even 10
    );
}

test "letrec mutual recursion" {
    try memutil.checkAllocationFailures(.exhaustive, testLetrecMutualRecursion, .{});
}

fn testLetrecMethod(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A letrec-selected value resolves through `getCommandFromValue`'s `.letrec`
    // branch, not its `.closure` branch. `[applymethod]` validates methods
    // through both branches separately, so this exercises the `.letrec` one:
    // does `self` write back correctly when the method was reached via letrec?
    try interp.testExpectScriptResult("count 8",
        \\ method scope::bump {self n} {
        \\     dict set self count [+ [dict get $self count] $n]
        \\     return done
        \\ }
        \\ set bump [letrec select $scope bump]
        \\ lindex [applymethod $bump {count 5} 3] 0
    );
}

test "letrec method" {
    try memutil.checkAllocationFailures(.exhaustive, testLetrecMethod, .{});
}

fn testLetrecNew(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // `[letrec new $scope]` builds the whole self-dispatch table in one call,
    // instead of a `letrec select` per peer.
    try interp.testExpectScriptResult("ping pong ping",
        \\ method scope::ping {self n} {
        \\     set self::path [concat $self::path ping]
        \\     if {$n <= 0} { return $self::path }
        \\     return [self::pong [- $n 1]]
        \\ }
        \\ method scope::pong {self n} {
        \\     set self::path [concat $self::path pong]
        \\     if {$n <= 0} { return $self::path }
        \\     return [self::ping [- $n 1]]
        \\ }
        \\ set self [dict merge {path {}} [letrec new $scope]]
        \\ self::ping 2
    );
}

test "letrec new" {
    try memutil.checkAllocationFailures(.exhaustive, testLetrecNew, .{});
}

// Writing through a dict-sugar path must copy-on-write exactly like the plain
// nested form does. `set b $a` leaves both names on the same dict, so mutating
// through `b` may not be visible through `a`.
fn testDictSugarWriteDoesNotAlias(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("1 2",
        \\ set a [dict create inner [dict create k 1]]
        \\ set b $a
        \\ dict set b::inner k 2
        \\ list [dict get $a::inner k] [dict get $b::inner k]
    );
}

test "dict sugar write does not alias" {
    try memutil.checkAllocationFailures(.exhaustive, testDictSugarWriteDoesNotAlias, .{});
}

// The plain-nested control for the test above: same two dicts, same mutation,
// reached without the `::` path. This one passes today.
fn testPlainNestedWriteDoesNotAlias(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("1 2",
        \\ set a [dict create inner [dict create k 1]]
        \\ set b $a
        \\ dict set b inner k 2
        \\ list [dict get $a::inner k] [dict get $b::inner k]
    );
}

test "plain nested write does not alias" {
    try memutil.checkAllocationFailures(.exhaustive, testPlainNestedWriteDoesNotAlias, .{});
}

// A nested write must invalidate the cached string rep of every dict on the path.
fn testDictSugarWriteInvalidatesParentString(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("inner {k 2}",
        \\ set a [dict create inner [dict create k 1]]
        \\ set forceStringRep "$a"
        \\ dict set a::inner k 2
        \\ set a
    );
}

test "dict sugar write invalidates parent string" {
    try memutil.checkAllocationFailures(.exhaustive, testDictSugarWriteInvalidatesParentString, .{});
}

// The plain-nested control for the test above.
fn testPlainNestedWriteInvalidatesParentString(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("inner {k 2}",
        \\ set a [dict create inner [dict create k 1]]
        \\ set forceStringRep "$a"
        \\ dict set a inner k 2
        \\ set a
    );
}

test "plain nested write invalidates parent string" {
    try memutil.checkAllocationFailures(.exhaustive, testPlainNestedWriteInvalidatesParentString, .{});
}

fn testLetrecSelfDictSugar(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("ping pong ping",
        \\ method scope::ping {self n} {
        \\     set self::path [concat $self::path ping]
        \\     if {$n <= 0} { return $self::path }
        \\     return [self::pong [- $n 1]]
        \\ }
        \\ method scope::pong {self n} {
        \\     set self::path [concat $self::path pong]
        \\     if {$n <= 0} { return $self::path }
        \\     return [self::ping [- $n 1]]
        \\ }
        \\ set ping [letrec select $scope ping]
        \\ set pong [letrec select $scope pong]
        \\ set self [dict create path {} ping $ping pong $pong]
        \\ self::ping 2
    );
}

test "letrec self dict sugar" {
    try memutil.checkAllocationFailures(.exhaustive, testLetrecSelfDictSugar, .{});
}

fn testApplyMethodLeavesArgument(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Called through [apply], a method's changes to `self` are dropped rather
    // than written back to the variable that was passed in.
    try interp.testExpectScriptResult("a 0",
        \\ method m {self} { set self::a 1 }
        \\ set o {a 0}
        \\ apply $m $o
        \\ set o
    );
}

test "apply on a method leaves its argument alone" {
    try memutil.checkAllocationFailures(.exhaustive, testApplyMethodLeavesArgument, .{});
}

fn testTailcallBasicFactorial(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("3628800",
        \\ fn scope::fac {x {val 1}} {
        \\   if {$x <= 2} {
        \\     expr {$x * $val}
        \\   } else {
        \\     tailcall fac [expr {$x - 1}] [expr {$x * $val}]
        \\   }
        \\ }
        \\ set fac [letrec select $scope fac]
        \\ fac 10
    );
}

test "tailcall basic factorial" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallBasicFactorial, .{});
}

fn testTailcallInTry(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("13",
        \\ set x 0
        \\ fn scope::a {} { upvar x x; incr x }
        \\ fn scope::b {} { upvar x x; incr x 4; try { tailcall a } finally { incr x 8 } }
        \\ set b [letrec select $scope b]
        \\ b
        \\ set x
    );
}

test "tailcall in try" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallInTry, .{});
}

fn testTailcallDoesReturn(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("5",
        \\ set x 0
        \\ fn scope::a {} { upvar x x; incr x }
        \\ fn scope::b {} { upvar x x; incr x 4; tailcall a; incr x 8 }
        \\ set b [letrec select $scope b]
        \\ b
        \\ set x
    );
}

test "tailcall does return" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallDoesReturn, .{});
}

fn testUplevelThroughAnIntermediateCall(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("hello",
        \\ fn inner {} { uplevel { set valueInOuterScope } }
        \\ fn outer {} { uplevel { inner } }
        \\ set valueInOuterScope "hello"
        \\ outer
    );
}

test "uplevel through an intermediate call" {
    try memutil.checkAllocationFailures(.exhaustive, testUplevelThroughAnIntermediateCall, .{});
}

fn testTailcallUplevelInteraction(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("c c",
        \\ fn c {} { return c }
        \\ fn b {} {
        \\   lappend result [uplevel 1 a c]
        \\   lappend result [uplevel 1 a c]
        \\ }
        \\ fn a {cmd} { tailcall $cmd }
        \\ a b
    );
}

test "tailcall uplevel interaction" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallUplevelInteraction, .{});
}

fn testTailcallPassesThroughReturn(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("ok",
        \\ fn a {script} {
        \\   tailcall foreach i {1 2 3} $script
        \\ }
        \\ fn b {} {
        \\   a {return ok}
        \\   return bad
        \\ }
        \\ b
    );
}

test "tailcall passes through return" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallPassesThroughReturn, .{});
}

test "tailcall large number of invocations" {
    // Not an allocation-failure test; the 3000-deep tailcall chain is just
    // slow, and this option is the build's opt-in for slow tests.
    if (!options.full_oom_testing) return;

    const ta = std.testing.allocator;
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("1",
        \\ fn scope::a {n} {
        \\   if {$n == 0} { return 1 }
        \\   incr n -1
        \\   tailcall a $n
        \\ }
        \\ set a [letrec select $scope a]
        \\ a 3000
    );
}

fn testTailcallThroughUplevel(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("1",
        \\ fn d {} { return [vm level] }
        \\ fn c {} { tailcall d }
        \\ fn b {} { uplevel 1 c }
        \\ fn a {} { tailcall b }
        \\ a
    );
}

test "tailcall through uplevel" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallThroughUplevel, .{});
}

fn testTailcallChained(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("1",
        \\ fn c {} { return [vm level] }
        \\ fn b {} { tailcall tailcall c }
        \\ fn a {} { b }
        \\ a
    );
}

test "tailcall chained" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallChained, .{});
}

fn testTailcallUplevel(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("2",
        \\ fn c {} { return [vm level] }
        \\ fn b {} { uplevel 1 tailcall c }
        \\ fn a {} { b }
        \\ a
    );
}

test "tailcall uplevel" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallUplevel, .{});
}

fn testTailcallErrorStackTracksReplacementArgs(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("true false",
        \\ fn b {z} { error boom }
        \\ fn a {x} { tailcall b REPLACEMENT_ARG }
        \\ catch { a ORIGINAL_ARG } msg opts
        \\ set stack [dict get $opts -errorstack]
        \\ list [string match {*REPLACEMENT_ARG*} $stack] [string match {*ORIGINAL_ARG*} $stack]
    );
}

test "tailcall error stack tracks replacement args" {
    try memutil.checkAllocationFailures(.exhaustive, testTailcallErrorStackTracksReplacementArgs, .{});
}

test "heap arena recycles" {
    const ta = std.testing.allocator;

    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Every `$i` interpolation stringifies an inline integer into the arena, and
    // every command allocates its argument array there, so this loop is the
    // shape that used to grow without bound.
    const loop =
        \\ set total 0
        \\ for {set i 0} {$i < 40} {incr i} {
        \\   set label "value $i"
        \\   set total [+ $total $i]
        \\ }
        \\ return $total
    ;

    // Warm up first: the arena has to reach its steady-state chunk count before
    // the comparison means anything, since early rounds legitimately allocate.
    try interp.testExpectScriptResult("780", loop);
    const warmed = heap.local_arena_instance.queryCapacity();

    // Far more work than the warmup. Without a rewind this grows every round.
    for (0..20) |_| try interp.testExpectScriptResult("780", loop);

    try std.testing.expectEqual(warmed, heap.local_arena_instance.queryCapacity());
}

test "arena scratch does not scale with the work a script does" {
    const ta = std.testing.allocator;
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A loop reclaims per iteration, since its body is its own evaluation.
    try interp.testExpectScriptResult("", "for {set i 0} {$i < 10} {incr i} { set s \"v $i\" }");
    const small_loop = heap.local_arena_instance.queryCapacity();
    try interp.testExpectScriptResult("", "for {set i 0} {$i < 400} {incr i} { set s \"v $i\" }");
    try std.testing.expectEqual(small_loop, heap.local_arena_instance.queryCapacity());

    // A long flat script is the case the two reset points differ on: it is one
    // evaluation, so only the per-command reset keeps it from accumulating every
    // command's argument array until the script ends.
    var flat: std.ArrayList(u8) = .empty;
    defer flat.deinit(heap.global_gpa);
    for (0..400) |n| {
        var line: [64]u8 = undefined;
        try flat.appendSlice(heap.global_gpa, try std.fmt.bufPrint(&line, "set v{} {}\n", .{ n, n }));
    }
    _ = try interp.testRunScript(flat.items);
    try std.testing.expectEqual(small_loop, heap.local_arena_instance.queryCapacity());
}

fn testSubstReportsAParseErrorWithoutFaulting(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try memutil.expectErrorOrOom(error.EvalError, interp.testRunScript("subst {[}"));
}

test "subst reports a parse error without faulting" {
    try memutil.checkAllocationFailures(.exhaustive, testSubstReportsAParseErrorWithoutFaulting, .{});
}

fn testSubstBasic(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("$x", "subst {\\$x}");
    try interp.testExpectScriptError(error.EvalError,
        \\wrong # args: should be "subst ?options? string"
    , "subst");
    try interp.testExpectScriptError(error.EvalError,
        \\bad option "a": must be -nocommands, -novariables, or -nobackslashes
    , "subst a b c");

    // The valid options are accepted (not just rejected-as-bad), and each
    // actually suppresses its own kind of substitution while leaving the
    // others alone.
    try interp.testExpectScriptResult("v", "set x v; subst {$x}");
    try interp.testExpectScriptResult("v", "set x v; subst -nocommands {$x}");
    try interp.testExpectScriptResult("$x", "set x v; subst -novariables {$x}");
    try interp.testExpectScriptResult("[set x]", "set x v; subst -nocommands {[set x]}");
    try interp.testExpectScriptResult("v", "set x v; subst -novariables {[set x]}");
    // With backslashes off the `\` stays literal, but `$x` still substitutes.
    try interp.testExpectScriptResult("\\v", "set x v; subst -nobackslashes {\\$x}");
    // Several options at once.
    try interp.testExpectScriptResult("$x[set x]", "set x v; subst -nocommands -novariables {$x[set x]}");
}

test "subst basic" {
    try memutil.checkAllocationFailures(.exhaustive, testSubstBasic, .{});
}

fn testExpressionSugar(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("2", "return $(1 + 1)");
    try interp.testExpectScriptResult("7", "set x 3; return $($x * 2 + 1)");

    // Ends at the balancing paren, not the first one.
    try interp.testExpectScriptResult("9", "return $((1 + 2) * 3)");

    // It substitutes like any other word.
    try interp.testExpectScriptResult("a2b", "return a$(1 + 1)b");
    try interp.testExpectScriptResult("4", "return $([+ 1 1] * 2)");
    try interp.testExpectScriptResult("2", "return \"$(1 + 1)\"");
    try interp.testExpectScriptResult("$(1 + 1)", "return {$(1 + 1)}");

    // Nested in an expression it's just grouping.
    try interp.testExpectScriptResult("8", "return [expr {$(1 + 3) * 2}]");
    try interp.testExpectScriptResult("8", "return [expr {2 * $(1 + 3)}]");
    try interp.testExpectScriptResult("6", "return $($(1 + 1) * 3)");
}

test "expression sugar" {
    try memutil.checkAllocationFailures(.exhaustive, testExpressionSugar, .{});
}

fn testExpressionSugarDoesNotCaptureDictSugar(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // After a name the '(' is ordinary text, so this is `foo` followed by "(bar)".
    try interp.testExpectScriptResult("1(bar)", "set foo 1; return $foo(bar)");
}

test "expression sugar does not capture dict sugar" {
    try memutil.checkAllocationFailures(.exhaustive, testExpressionSugarDoesNotCaptureDictSugar, .{});
}

fn testExpressionSugarErrors(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptError(error.EvalError, "unmatched \"(\"", "return $(1 + 1");
    try interp.testExpectScriptError(error.EvalError, "unmatched \"(\"", "return $(");

    // Scans to end of input, then reports against the '(' rather than whatever
    // it swallowed on the way.
    try interp.testExpectScriptError(error.EvalError, "unmatched \"(\"",
        \\ set x $(1 + 1
        \\ puts hello
    );

    try memutil.expectErrorOrOom(error.EvalError, interp.testRunScript("return $(1 +)"));

    // Empty is an error, not the empty string. Message is pinned in `expr_parse.zig`.
    try memutil.expectErrorOrOom(error.EvalError, interp.testRunScript("return $()"));
    try memutil.expectErrorOrOom(error.EvalError, interp.testRunScript("return [expr {}]"));
}

fn testRandIsInUnitInterval(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Regression: this was built with @bitCast rather than @floatFromInt, so
    // the divisor was negative zero and the numerator was random bits read as
    // a double. Every draw came back as an infinity.
    try interp.testExpectScriptResult("true",
        \\ set ok true
        \\ for {set i 0} {$i < 200} {incr i} {
        \\     set r [expr {rand()}]
        \\     if {!($r >= 0.0 && $r < 1.0)} { set ok false }
        \\ }
        \\ set ok
    );

    // Seeding is reproducible.
    try interp.testExpectScriptResult("true",
        \\ expr {srand(42)}
        \\ set a [expr {rand()}]
        \\ expr {srand(42)}
        \\ expr {$a == rand()}
    );
}

test "rand is in the unit interval" {
    try memutil.checkAllocationFailures(.exhaustive, testRandIsInUnitInterval, .{});
}

test "expression sugar errors" {
    try memutil.checkAllocationFailures(.exhaustive, testExpressionSugarErrors, .{});
}

fn testTernaryPrecedence(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // The condition is the whole comparison, not just its right operand.
    try interp.testExpectScriptResult("-Wall",
        \\ set os linux
        \\ return [expr {$os eq "linux" ? {-Wall} : {}}]
    );
    try interp.testExpectScriptResult("", "set os mac; return [expr {$os eq \"linux\" ? {-Wall} : {}}]");
    try interp.testExpectScriptResult("yes", "return [expr {1 + 1 == 2 ? \"yes\" : \"no\"}]");
}

test "ternary precedence" {
    try memutil.checkAllocationFailures(.exhaustive, testTernaryPrecedence, .{});
}

fn testParsing(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Make sure we handle "character after close brace" correctly. It's fine for
    // a bracket to be after a brace in a script context.
    try interp.testExpectScriptResult("2",
        \\ set x [expr {1 + 1}]
        \\ set x
    );

    // It should also work with argument expansion.
    try interp.testExpectScriptResult("3",
        \\ set items {1 2}
        \\ set x [+ {*}$items]
        \\ set x
    );

    try interp.testExpectScriptResult("hello world",
        \\ set x "hello world"
        \\ # multiple
        \\
        \\ # separated
        \\
        \\ # comments
        \\ set x
    );
}

test "parsing" {
    try memutil.checkAllocationFailures(.exhaustive, testParsing, .{});
}

fn testFnOptionalArgs(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    _ = try interp.testRunScript("fn greet {a {b 3}} { + $a $b }");
    try interp.testExpectScriptResult("3", "greet 0");
    try interp.testExpectScriptResult("7", "greet 3 4");
}

test "fn optional args" {
    try memutil.checkAllocationFailures(.exhaustive, testFnOptionalArgs, .{});
}

fn testFnVarargs(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("10 20 30",
        \\ fn collect {args} { set args }
        \\ collect 10 20 30
    );
}

test "fn varargs" {
    try memutil.checkAllocationFailures(.exhaustive, testFnVarargs, .{});
}

fn testFnInDict(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Exercises the path where a closure lives inside a dict and is retrieved
    // back as a .closure-tagged object, then dispatched.
    try interp.testExpectScriptResult("7",
        \\ fn add {a b} { + $a $b }
        \\ set ops::add $add
        \\ ops::add 3 4
    );
}

test "fn in dict" {
    try memutil.checkAllocationFailures(.exhaustive, testFnInDict, .{});
}

fn testFnParsing(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A manually-constructed fn string exercises parseClosure directly, since
    // there is no .closure tag to shortcut through.
    try interp.testExpectScriptResult("30",
        \\ set foo "fn impl {{a b} {+ \$a \$b}} scope [ref { + {nativefn +}}]"
        \\ foo 10 20
    );
}

test "fn parsing" {
    try memutil.checkAllocationFailures(.exhaustive, testFnParsing, .{});
}

fn testMethodAsFn(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptError(error.EvalError,
        \\method "greet" cannot be invoked as function
    ,
        \\ method greet {self} { puts "hello" }
        \\ greet
    );
}

test "method as fn" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodAsFn, .{});
}

fn testMethodAnonymousViaApplymethod(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("{counter 8} 8",
        \\ set method [method {self x} {
        \\   incr self::counter $x
        \\   return $self::counter
        \\ }]
        \\ applymethod $method {counter 5} 3
    );
}

test "method anonymous via applymethod" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodAnonymousViaApplymethod, .{});
}

fn testMethodArbitrarySelfName(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("fido",
        \\ set Dog {name fido}
        \\ method Dog::getName {this} { return $this::name }
        \\ Dog::getName
    );
}

test "method arbitrary self name" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodArbitrarySelfName, .{});
}

fn testMethodUpdatesSelf(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("rex",
        \\ set doggo {name fido}
        \\ method doggo::rename {self newName} {
        \\   set self::name $newName
        \\ }
        \\ doggo::rename rex
        \\ dict get $doggo name
    );
}

test "method updates self" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodUpdatesSelf, .{});
}

fn testMethodParseableByApplymethod(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("{x 5} 10",
        \\ set method "method impl {{self y} {+ \$self::x \$y}} scope [ref {+ {nativefn +}}]"
        \\ applymethod $method {x 5} 5
    );
}

test "method parseable by applymethod" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodParseableByApplymethod, .{});
}

fn testMethodLexicalScopeCapture(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("55",
        \\ set multiplier 5
        \\ set scoreboard {base 5}
        \\ method scoreboard::score {self scored} { + $self::base [* $scored $multiplier] }
        \\ scoreboard::score 10
    );
}

test "method lexical scope capture" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodLexicalScopeCapture, .{});
}

fn testMethodInNestedObject(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("15",
        \\ set inner {a 5}
        \\ set outer [dict create inner $inner b 10]
        \\ method outer::inner::frobnicate {self x} {
        \\   return [+ $self::a $x]
        \\ }
        \\ outer::inner::frobnicate 10
    );
}

test "method in nested object" {
    try memutil.checkAllocationFailures(.exhaustive, testMethodInNestedObject, .{});
}

test "method object copying" {
    // This test makes sure that duplicated objects remain immutable.

    var interp = try common.testStart(std.testing.allocator);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("fido",
        \\ set Dog::rename [method {self newName} {
        \\   dict set self name $newName
        \\ }]
        \\ set doggo [dict merge $Dog {name fido}]
        \\ set doggoClone $doggo
        \\ doggo::rename rex
        \\ dict get $doggoClone name
    );
}

/// Get the full stack trace as a Tcl list string.
fn traceString(interp: *Interp) ![]const u8 {
    const trace = interp.stack_trace.asValue() orelse return error.NoStackTrace;
    return try trace.getString();
}

fn testApplyNamedClosure(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("30",
        \\ fn add {a b} { + $a $b }
        \\ apply $add 10 20
    );
}

test "apply named closure" {
    try memutil.checkAllocationFailures(.exhaustive, testApplyNamedClosure, .{});
}

fn testApplyAnonymousClosure(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult("hello world",
        \\ apply [fn {a b} { append a " " $b }] hello world
    );
}

test "apply anonymous closure" {
    try memutil.checkAllocationFailures(.exhaustive, testApplyAnonymousClosure, .{});
}

fn testStackTraceInGlobalFrame(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    const script =
        \\ set x 1
        \\ set y 2
        \\ / 1 0
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("{} {} 3 {/ 1 0}", try traceString(&interp));
}

test "stack trace in global frame" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInGlobalFrame, .{});
}

fn testStackTraceInNestedClosure(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    const script =
        \\ fn bad {} {
        \\   / 1 0
        \\ }
        \\ bad
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("bad {} 2 {/ 1 0} {} {} 4 bad", try traceString(&interp));
}

test "stack trace in nested closure" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInNestedClosure, .{});
}

fn testStackTraceInCommandSubstitution(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Both the command-substitution eval frame and the outer eval frame share the same call
    // frame (global), so dedup collapses them to one trace entry. That entry's line comes
    // from source_info on the [/ 1 0] token, which points to where the substitution appears
    // in the outer script — line 2 — even though / 1 0 is line 1 of the inner script.
    const script =
        \\ set x 1
        \\ puts [/ 1 0]
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("{} {} 2 {/ 1 0}", try traceString(&interp));
}

test "stack trace in command substitution" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInCommandSubstitution, .{});
}

fn testStackTraceIdenticalTextAtTwoLines(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Both bodies have the same text and run in the same scope. The nested
    // body's location comes from the parse, so the second must not reuse the
    // first's parse, or the error would point at line 2.
    const script =
        \\ catch { if {true} {
        \\   / 1 0
        \\ } }
        \\ eval { if {true} {
        \\   / 1 0
        \\ } }
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("{} {} 5 {/ 1 0}", try traceString(&interp));
}

test "stack trace for identical text at two lines" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceIdenticalTextAtTwoLines, .{});
}

fn testStackTraceInEvaluatedList(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A list has no location of its own, so the trace uses its first word's,
    // which is where [list] was called.
    const script =
        \\ set x 1
        \\ set cmd [list / 1 0]
        \\ eval $cmd
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("{} {} 2 {/ 1 0}", try traceString(&interp));
}

test "stack trace in an evaluated list" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInEvaluatedList, .{});
}

fn testStackTraceInEvaluatedListWithString(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Generating the list's string doesn't send it down the script path, so
    // the location still comes from where [list] was called.
    const script =
        \\ set x 1
        \\ set cmd [list / 1 0]
        \\ set copy "<$cmd>"
        \\ eval $cmd
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("{} {} 2 {/ 1 0}", try traceString(&interp));
}

test "stack trace in an evaluated list with a generated string" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInEvaluatedListWithString, .{});
}

fn testEvalListParsedFromScript(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // `$s` becomes a list of six items, but it still holds the string it was
    // parsed from, which is two commands.
    try interp.testExpectScriptResult("1 2",
        \\ set s "set a 1\nset b 2"
        \\ llength $s
        \\ eval $s
        \\ list $a $b
    );
}

test "eval of a list parsed from a script runs the script" {
    try memutil.checkAllocationFailures(.exhaustive, testEvalListParsedFromScript, .{});
}

fn testStackTraceInClosureWithListBody(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A closure's body goes through the same list path as [eval], so the
    // location comes from where [list] built the body.
    const script =
        \\ set x 1
        \\ fn f {} [list / 1 0]
        \\ f
    ;
    try interp.testExpectScriptError(error.EvalError, "division by zero", script);
    try testing.expectEqualStrings("f {} 2 {/ 1 0} {} {} 3 f", try traceString(&interp));
}

test "stack trace in a closure whose body is a list" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceInClosureWithListBody, .{});
}

fn testClosureTextEvaluatedAsScript(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // [eval] caches the parse of `c` as a script, whatever running it does, so
    // calling `c` must not find that parse as its body. Without a scope, the
    // closure can't see any commands, so its body is empty.
    try interp.testExpectScriptResult("",
        \\ set c {fn impl {{} {}}}
        \\ catch {eval $c}
        \\ apply $c
    );
}

test "closure text evaluated as a script still runs its body" {
    try memutil.checkAllocationFailures(.exhaustive, testClosureTextEvaluatedAsScript, .{});
}

fn testStackTraceLineNumberCorrectDedup(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // foo and bar have identical body text. Each closure has a unique `closure_id`, so each
    // body gets its own parsed_scripts entry — no sharing. The absolute line for each
    // must be correct, coming from source_info.line_no on the body Handle.
    //
    // foo's { is on line 1 → / 1 0 at relative line 2 → absolute line 2.
    // bar's { is on line 4 → / 1 0 at relative line 2 → absolute line 5.
    const script_foo =
        \\ fn foo {} {
        \\   / 1 0
        \\ }
        \\ fn bar {} {
        \\   / 1 0
        \\ }
        \\ foo
    ;
    const count_before_foo = interp.parsed_scripts.mapping.count();
    try interp.testExpectScriptError(error.EvalError, "division by zero", script_foo);
    try testing.expectEqual(count_before_foo + 2, interp.parsed_scripts.mapping.count());
    try testing.expectEqualStrings("foo {} 2 {/ 1 0} {} {} 7 foo", try traceString(&interp));

    const script_bar =
        \\ fn foo {} {
        \\   / 1 0
        \\ }
        \\ fn bar {} {
        \\   / 1 0
        \\ }
        \\ bar
    ;
    const count_before_bar = interp.parsed_scripts.mapping.count();
    try interp.testExpectScriptError(error.EvalError, "division by zero", script_bar);
    // bar has a distinct `closure_id` from foo, so it gets its own parsed_scripts entry even
    // though the body text is identical -- the ParsedScript is NOT shared.
    try testing.expectEqual(count_before_bar + 2, interp.parsed_scripts.mapping.count());
    try testing.expectEqualStrings("bar {} 5 {/ 1 0} {} {} 7 bar", try traceString(&interp));
}

test "stack trace line number correct dedup" {
    try memutil.checkAllocationFailures(.exhaustive, testStackTraceLineNumberCorrectDedup, .{});
}

fn testUnknown(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult(
        "badfunction foo bar",
        \\ fn unknown {args} { return $args }
        \\ badfunction foo bar
        ,
    );

    // [unknown] resolves from the frame the missing command ran in, so closures
    // see it through their captured scope.
    try interp.testExpectScriptResult(
        "lexical badfunction x",
        \\ fn unknown {args} { return "lexical $args" }
        \\ fn g {} { badfunction x }
        \\ g
        ,
    );
}

fn testUnknownIsScoped(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A local [unknown] only handles misses in its own frame.
    try interp.testExpectScriptResult(
        "local badfunction a b",
        \\ fn f {} {
        \\     fn unknown {args} { return "local $args" }
        \\     badfunction a b
        \\ }
        \\ f
        ,
    );
    try interp.testExpectScriptError(error.EvalError, "invalid command name \"badfunction\"", "badfunction a b");
}

test "unknown is scoped" {
    try memutil.checkAllocationFailures(.exhaustive, testUnknownIsScoped, .{});
}

test "unknown" {
    try memutil.checkAllocationFailures(.exhaustive, testUnknown, .{});
}

fn testArgExpansion(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    try interp.testExpectScriptResult(
        "bar baz",
        \\ fn foo {args} { return $args }
        \\ foo bar baz
        ,
    );
}

test "arg expansion" {
    try memutil.checkAllocationFailures(.exhaustive, testArgExpansion, .{});
}

fn testExprInNi(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // `in`/`ni` match against list *elements*, not substrings of the
    // right-hand side's raw string form. "p" is a substring of "colorMap"
    // but not an element of the one-item list {colorMap}.
    try interp.testExpectScriptResult("false", "expr {\"p\" in {colorMap}}");
    try interp.testExpectScriptResult("false", "expr {\"o\" in {colorMap}}");
    try interp.testExpectScriptResult("true", "expr {\"colorMap\" in {colorMap}}");
    try interp.testExpectScriptResult("true", "expr {\"b\" in {a b c}}");
    try interp.testExpectScriptResult("false", "expr {\"z\" in {a b c}}");
    try interp.testExpectScriptResult("true", "expr {\"z\" ni {a b c}}");
    try interp.testExpectScriptResult("false", "expr {\"b\" ni {a b c}}");
}

test "expr in/ni match list elements, not substrings" {
    try memutil.checkAllocationFailures(.exhaustive, testExprInNi, .{});
}

fn testExprInterpolatedString(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A quoted string inside expr can contain $var substitutions, same as
    // a quoted string anywhere else -- `nextExpressionToken` must resume
    // scanning the same string (not start a new one, and not misparse the
    // resumed literal text as operators) after each one.
    try interp.testExpectScriptResult("bar", "set foo bar; expr {\"$foo\"}");
    try interp.testExpectScriptResult("prebar", "set foo bar; expr {\"pre$foo\"}");
    try interp.testExpectScriptResult("bar post", "set foo bar; expr {\"$foo post\"}");
    try interp.testExpectScriptResult("bar/mid/bar", "set foo bar; expr {\"$foo/mid/$foo\"}");
    try interp.testExpectScriptResult("literal, no vars", "expr {\"literal, no vars\"}");
    try interp.testExpectScriptResult("", "expr {\"\"}");

    // Dict-sugar variable names (containing `::`) inside an interpolated
    // expr string -- the original failing case this was found from.
    try interp.testExpectScriptResult(
        "/home/x/y/bar",
        "set foo bar; set d [dict create HOME /home/x]; expr {\"$d::HOME/y/$foo\"}",
    );

    // The false branch of a ternary is itself an interpolated string.
    try interp.testExpectScriptResult(
        "elsebar",
        "set foo bar; expr {1 == 2 ? \"then\" : \"else$foo\"}",
    );

    // Escapes are processed alongside the substitution.
    try interp.testExpectScriptResult("bar\nbar", "set foo bar; expr {\"$foo\\n$foo\"}");

    // [cmd] substitution works inside a quoted expr string too.
    try interp.testExpectScriptResult("cmd:bar:end", "set foo bar; expr {\"cmd:[set foo]:end\"}");
}

test "expr quoted strings support $var and [cmd] interpolation" {
    try memutil.checkAllocationFailures(.exhaustive, testExprInterpolatedString, .{});
}

fn testExprComparisonIsStrict(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // In normal Tcl, `"hello" == "hello"` is a valid expr script, since
    // it falls back to string comparison if both sides can't be parsed
    // as numbers. I don't like implicit casting, so I've made `==` strict.
    // Use `eq` for string comparison instead.
    try interp.testExpectScriptError(error.EvalError,
        \\expected float but got "abc"
    , "expr {\"abc\" == \"abc\"}");
    try interp.testExpectScriptResult("true", "expr {\"abc\" eq \"abc\"}");
    try interp.testExpectScriptResult("false", "expr {\"abc\" eq \"def\"}");

    // Booleans are not numbers, but `==`/`!=` compare two booleans. Only
    // when *both* sides are booleans, though: a boolean against a number or
    // string keeps hitting the strict failure.
    try interp.testExpectScriptResult("true", "expr {true == true}");
    try interp.testExpectScriptResult("false", "expr {true == false}");
    try interp.testExpectScriptResult("true", "expr {true != false}");

    // String operands shimmer to booleans for `==`/`!=`, the same way
    // numeric strings shimmer to numbers.
    try interp.testExpectScriptResult("true", "expr {\"true\" == true}");
    try interp.testExpectScriptResult("true", "expr {\"true\" != \"false\"}");
    try interp.testExpectScriptResult("true", "set x false; expr {$x == false}");

    // Ordering operators never accept booleans, not even two of them.
    try interp.testExpectScriptError(error.EvalError,
        \\expected float but got "true"
    , "expr {true < false}");

    // Mixed boolean/non-boolean comparisons still fail strictly.
    try interp.testExpectScriptError(error.EvalError,
        \\expected float but got "true"
    , "expr {true == 1}");
    try interp.testExpectScriptError(error.EvalError,
        \\expected float but got "true"
    , "expr {1 == true}");
    try interp.testExpectScriptError(error.EvalError,
        \\expected float but got "abc"
    , "expr {\"abc\" == true}");

    // Still numeric when both sides genuinely are numbers.
    try interp.testExpectScriptResult("true", "expr {1 == 1.0}");
    try interp.testExpectScriptResult("true", "expr {2 > 1}");
}

test "expr comparisons stay strictly numeric, no implicit casting" {
    try memutil.checkAllocationFailures(.exhaustive, testExprComparisonIsStrict, .{});
}

fn testListEval(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // A list runs as one command with its elements as the words, so a
    // word keeps whatever it carries, here a source location, instead of
    // being reparsed from the list's string form.
    try interp.testExpectScriptResult("lib.tcl 7",
        \\set body [vm source {body} lib.tcl 7]
        \\eval [list set copy $body]
        \\vm source $copy
    );
    try interp.testExpectScriptResult("lib.tcl 7",
        \\set body [vm source {body} lib.tcl 7]
        \\fn bind {value} { uplevel 1 [list set copy $value] }
        \\bind $body
        \\vm source $copy
    );

    // Same command as parsing the string form would give, including words
    // with spaces and an empty script.
    try interp.testExpectScriptResult("a {b c}", "eval [list list a {b c}]");
    try interp.testExpectScriptResult("", "eval [list]");
    try interp.testExpectScriptError(error.EvalError, "boom", "eval [list error boom]");

    // Once a list has a string form, it's parsed as usual.
    try interp.testExpectScriptResult("3",
        \\set script [list expr {1 + 2}]
        \\string length $script
        \\eval $script
    );
}

test "a list evaluates its elements directly as words" {
    try memutil.checkAllocationFailures(.exhaustive, testListEval, .{});
}

fn testSourceFileNameReleased(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);

    // Parsing an expression or a list out of a value with a source location
    // copies that location onto the parsed words, which must each hold their
    // own reference to the file name and nothing more.
    try interp.testExpectScriptResult("2 5",
        \\eval [vm source {
        \\    set sum [expr {1 + 1}]
        \\    set f [fn {x} {return $x}]
        \\    list $sum [f 5]
        \\} lib.tcl 1]
    );
}

test "parsing source-tagged values releases the file name" {
    try memutil.checkAllocationFailures(.exhaustive, testSourceFileNameReleased, .{});
}
