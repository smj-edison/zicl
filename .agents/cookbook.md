# Cookbook

Recipes for the `heap`/`objects`/`Interp` APIs (`src/heap.zig`, `src/objects.zig`, `src/Interp.zig`).

## Creating values and ref counting

Primitives (`integer`, `float`, `boolean`, `interned`) are inline in `Value` and never allocate; `dropReference` on them is a no-op. Allocating constructors return owned values.

```zig
const num = objects.Integer.new(42); // Inline Value; infallible.
const str = try objects.String.newValue("hello");
defer str.dropReference();

const list = try objects.List.new(&.{ str }); // References `str`; caller still drops both.
defer list.asHead().dropReference();

// Take ownership of an existing NUL-terminated buffer (freed automatically on error):
const bytes = try heap.global_gpa.dupeSentinel(u8, "built elsewhere", 0);
const owned = try objects.String.newOwning(bytes);
defer owned.asHead().dropReference();
```

Borrowing and slot replacement:

```zig
const kept = list.items[0].takeReference();
defer kept.dropReference();

var slot: heap.OptionalValue = .none;
slot.swap(str);      // Drops previous value (if any) and stores `str`.
slot.swapWithNone(); // Drops `str` and resets to `.none`.
```

## Shimmering with `Shimmerable`

```zig
var det: objects.ErrorDetails = undefined;
var shim: objects.Shimmerable = .{ .original = some_value };
defer shim.discardChanges();

const list = try objects.List.shimmerFrom(&det, &shim);
// Write back only if shimmering had to duplicate into a new object:
if (shim.shimmered.asValue()) |new_value| {
    const new_ref = try objects.HashReference.new(new_value.asPtr().?);
    some_slot.swap(new_ref.asHead().asValue());
}
```

- Use `.consume()` only when moving ownership of `shim.current()` into a slot you own (drops `original` and zeroes the buffer). Never pair `.consume()` with `defer shim.discardChanges()` -- use `errdefer shim.discardChanges()` instead.
- Helpers that shimmer an argument should accept `*Shimmerable` and let the caller own cleanup/writeback.

## Copy-on-write mutation

Prefer `Interp.asMutableInPlace` / `Value.asMutableInPlace` (see `[dict lappend]` in `src/commands/dict.zig`):

```zig
if (try interp.asMutableInPlace(List, existing)) |list_mut| {
    try list_mut.ensureUnusedCapacity(items.len);
    errdefer comptime unreachable; // Start of transaction.
    for (items) |*value_shim| list_mut.appendAssumeCapacity(value_shim.current());
    owner.asHead().commitMutation(); // Mutated in place; invalidate owner's string rep.
} else {
    const list_mut = try interp.duplicateAsType(List, existing);
    defer list_mut.asHead().dropReference();
    for (items) |*value_shim| try list_mut.append(value_shim.current());
    try storeBack(list_mut.asHead().asValue());
}
```

When a `Shimmerable` is already in hand, `shim.getMutable(T, &det)` returns an owned `*T` detached from the shim (it duplicates unless `shim.shimmered` is already mutable). Always drop it and write it back explicitly; do _not_ read `shim.current()` or `shim.consume()` for the mutated object:

```zig
const dict = try shim.getMutable(objects.Dictionary, &det);
defer dict.asHead().dropReference();
try dict.put(key, value);
try parent.put(child_key, dict.asHead().asValue());
```

## Implementing a new object type

Call `shim.prepareToShimmer(T)` before writing the new body. Never `errdefer shim.discardChanges()` inside `shimmerFrom` -- the caller owns the shim and handles cleanup on error.

```zig
pub const MyType = struct {
    field: i64,

    pub fn asHead(self: *MyType) *heap.Object {
        return heap.Object.from(MyType, self);
    }

    pub fn shimmerFrom(det: ?*objects.ErrorDetails, shim: *objects.Shimmerable) !*const MyType {
        if (shim.current().asType(MyType)) |existing| return existing;
        const parsed = try parse(det, try shim.getString());
        const body = try shim.prepareToShimmer(MyType);
        body.* = .{ .field = parsed };
        return body;
    }

    fn duplicate(src: *const heap.Object) !*heap.Object {
        const new_obj = try heap.Object.newObjectUninitialized(MyType);
        errdefer new_obj.head.freeBacking();
        try src.duplicateHeadOnto(new_obj.head);
        new_obj.body.field = src.asTypeConst(MyType).?.field;
        return new_obj.head;
    }

    fn freeInternalRep(obj: *heap.Object) void { _ = obj; }

    fn updateString(obj: *heap.Object) !void {
        const bytes = try objects.allocPrintZ("{}", .{obj.asType(MyType).?.field});
        try obj.setStringIgnoreRace(bytes);
    }

    fn enumerateStruct(
        obj: *const heap.Object,
        ctx: memutil.StructIterator,
        info: *const memutil.StructIterator.NodeInfo,
    ) memutil.StructIterator.Error!void {
        try ctx.addField(i64, info, "field", "{}", .{obj.asTypeConst(MyType).?.field});
    }

    pub const vtable: heap.Object.VTable = .zig(@typeName(MyType), .{
        .duplicate = duplicate,
        .free_internal_rep = freeInternalRep,
        .update_string = updateString,
        .make_crossthread = null,
        .enumerate_struct = enumerateStruct,
    });
};
```

Leaving vtable hooks `null` usually panics on dispatch (e.g., `null` `update_string` panics when stringified).

## Dict and list operations

```zig
// Dict creation, recursive lookup (`ValueSliceContext` or `ShimmerableSliceContext`), and `~parent` lookup:
const dict = try objects.Dictionary.new(&.{ key_foo, val1, key_bar, val2 });
defer dict.asHead().dropReference();

const path = objects.ValueSliceContext{ .items = &.{ key_foo, key_bar } };
var shim: objects.Shimmerable = .{ .original = dict_value };
defer shim.discardChanges();
const found = try objects.Dictionary.getRecursively(&det, &shim, path);
const linked = try objects.Dictionary.getFollowingLinks(&det, &shim, key_foo);
// `putRecursively` / `removeRecursively` require an already-mutable `*Dictionary` (via COW above).

// Lists: prefer `newFromShimmerables` for command args, and hold `*List` across ops to avoid re-shimmering.
const list = try objects.List.newFromShimmerables(args[1..]);
defer list.asHead().dropReference();
const item = list.items[0]; // Non-owning; call `takeReference()` if keeping it.
```

## Error handling with `ErrorDetails`

Object-level functions take `det: ?*ErrorDetails`. On non-OOM errors, `det.message` is heap-allocated and caller-owned (free it or pass to `interp.wrapError`). Pass `null` when only the error code is needed.

```zig
var det: objects.ErrorDetails = undefined;
const n = objects.Integer.parse(&det, bytes) catch |err| switch (err) {
    error.OutOfMemory => return error.OutOfMemory,
    error.BadInteger, error.IntegerOverflow => {
        defer heap.global_gpa.free(det.message);
        return err;
    },
};
```

## Interned strings, hash refs, and cross-thread sharing

```zig
const interned_foo = heap.InternedString.newValue("foo"); // Rodata Value, no allocation.
// Predefined: `heap.interned_empty_string`, `objects.interned_tilde_parent`.

// Content-address an object (renders as `blake3.<base64url>~`; freezes object as cross-thread):
const hash = try obj.getHashRegistering(); // Idempotent.

// Resolve a `blake3.<base64url>~` string on any thread:
var shim: objects.Shimmerable = .{ .original = hash_string_value };
defer shim.discardChanges();
const resolved = try objects.HashReference.shimmerFrom(&det, &shim); // `resolved.ref` is referenced.

// Mark cross-thread before handoff; caller must still establish happens-before (e.g. mutex/channel/join):
shared_value.makeCrossthread();
```

## Writing a command

Commands live in `src/commands/`, take `args: []Shimmerable` (`args[0]` is the command name, unowned), and set results on `interp`. Prefer `interp.get*` helpers over manual `ErrorDetails` + `interp.wrapError`.

```zig
const common = @import("common.zig");
const objects = common.objects;
const Interp = common.Interp;
const Shimmerable = common.Shimmerable;

/// [double]
pub fn doubleCmd(interp: *Interp, args: []Shimmerable) Interp.Error!void {
    const value = try interp.getInteger(&args[1]);
    interp.setResultOwning(objects.Integer.new(value * 2));
}

pub fn registerCommands(interp: *Interp) !void {
    // Min/max arity exclude the command name.
    try common.registerCommand(interp, "double", doubleCmd, "value", 1, 1);
}
```

Wire new modules into `registerSafeCoreCommands` or `registerCoreCommands` in `src/commands/common.zig`.

## Testing with OOM sweeps

Core object tests sweep on every run; interpreter tests use `memutil.checkAllocationFailures`:

```zig
fn testString(ta: std.mem.Allocator) !void {
    try heap.testStart(ta, null);
    defer heap.testFinish();
    const str = try objects.String.newValue("hello");
    defer str.dropReference();
    try testing.expectEqualStrings("hello", try str.getString());
}
test "string" {
    try testing.checkAllAllocationFailures(testing.allocator, testString, .{});
}

fn testDouble(ta: std.mem.Allocator) !void {
    var interp = try common.testStart(ta);
    defer common.testFinish(&interp);
    try interp.testExpectScriptResult("84", "double 42");
    try interp.testExpectScriptError(error.EvalError, "expected integer but got \"x\"", "double x");
}
test "double" {
    try memutil.checkAllocationFailures(.exhaustive, testDouble, .{});
}
```

If a test's lifetimes genuinely cannot survive mid-way OOM, document why with `.{ .unsupported = "reason" }`.
