# AGENTS.md

Guidance for coding agents working in **zicl**, a Tcl-inspired interpreter in Zig designed for Folk Computer (https://folk.computer/).

## Design Constraints

- **OOM is recoverable.** Every OOM path must recover cleanly with zero memory leaks.
- **Fail fast and loud.** Do not write defensive code; panic loudly or report a clear user error. Never leave unimplemented code silently.
- **Cross-thread sharing is first-class.** Objects opt in via `Object.makeCrossthread()`, recursively marking the object and its children and switching ref counts to atomics.
- **Interpreters can block indefinitely.** Blocking in C FFI (CPU or IO) is normal. Nothing may require an interpreter's owning thread to make progress; foreign threads free cross-thread objects directly via atomic ref counts with no deferred queue.
- **Everything is transparently a string.** An object's internal rep (`Object.vtable`) is ephemeral and may shimmer away. Data structures may only rely on the current vtable as an optimization.
- **No standard `malloc`/`free`.** Register custom allocators for all C FFI.

## Build, Test, and Benchmark

Always run `zig fmt` on any file you touch, without asking.

```bash
zig build
zig build run
zig build test --summary line                        # default runner is silent on success
zig build test -Dtest-filter="pattern" --summary line
```

Build options: `-Dtrace-mem=false` (disable ref/alloc tracing), `-Duse-llvm=true`, `-Dtoken-debugging=true`, `-Dsanitize-thread=true`, `-Dstatic-link` (default true), `-Duse-utf8` (default true), `-Dthreading` (default true).

```bash
# Full OOM sweep (fast check, then detailed trace on a specific failure)
zig build test -Dfull-oom-testing -Doptimize=ReleaseSafe --summary line
zig build test -Dfull-oom-testing -Dtest-filter="failing_test" -Dtrace-mem=true

# Fuzzing (-Duse-llvm=true required for coverage; without --fuzz, replays corpus only)
zig build test -Dtest-filter="Interp fuzz core" -Dtrace-mem=false -Duse-llvm=true --fuzz=200K

# Release / benchmark build (never benchmark with the self-hosted backend)
zig build -Doptimize=ReleaseSafe -Dtrace-mem=false
```

`ReleaseSafe` is the normal production build mode (matching fail-fast-and-loud), so safety-checked layout and runtime costs apply in production too.

### Testing Rules

- Use `memutil.checkAllocationFailures(.exhaustive, ...)` for interpreter/slow tests (runs once normally, sweeps under `-Dfull-oom-testing`). Use `testing.checkAllAllocationFailures` directly for cheap core-object tests.
- Heap tests use `heap.testStart(ta, null)` + `defer heap.testFinish()`. Interpreter tests use `common.testStart(ta)` + `defer common.testFinish(&interp)` (in `src/commands/common.zig`).
- Unit tests live inline in the file they cover. `Interp` provides `testRunScript`, `testExpectScriptResult`, and `testExpectScriptError`.

## Architecture

- **`src/heap.zig`**: `Value` (16-byte tagged union: inline `integer` i64, `float` f64, `boolean`, `interned` rodata string, or `pointer` to heap `Object`), `OptionalValue` (same 16 bytes with `none`), `Object` (80-byte header + inline `body_backing: [48]u8 align(8)`), `SpecialString` (>1024 bytes or containing hash refs, independently ref-counted), `global_gpa`, `registered_hashes`, `nativefn_registry`, `strpatch`.
- **`src/hashutil.zig`**: Blake3 hashing, `blake3.<hash>~` refs, `getHashesFromJoining`, `HashRegistry` (RwLock content-addressable store; representative unregisters at ref count 1), `quickHash`.
- **`src/objects.zig`**: Data types (`None`, `String`, `Integer`, `Float`, `Boolean`, `List`, `Dictionary`, `Index`, `Source`, `HashReference`; `Number` is a plain tagged union), `Shimmerable`, `Dictionary` `~parent` links + `flattenForKey`, `SubcommandParser`, `EnumConstructor`.
- **`src/evaltypes.zig`**: `Script`, `ParsedScriptCommand`, `Substitution`, `Expression`, `Closure`, `Letrec`, `NativeCommand`, `CachedNativeCommand`, `Error`/`EvalError`/`ReturnCode`.
- **`src/vartypes.zig`**: Epoch-cached variable resolution (`setVariable`, `getVariable`, `unsetVariable`, `setVariableUpvar`), `VarTable`, `CachedLocalVar`, `CachedLexicalVar`, `UpvarLink`, `DictSugar` (`var::key`).
- **`src/Interp.zig`**: Dual frame stack (call frames + eval frames), 4 content-hashed `LruCache`s (scripts, expressions, closures, substitutions), command dispatch, `Interp.get*` coercion helpers.
- **`src/memutil.zig`**: `ScopedArena`, `RingBufferAllocator`, `IndexedMemoryPool`, `LruCache`, `StructIterator`/`GraphWalker` (`enumerate_struct` vtable hook).
- **`src/leak_check.zig`**: `trace_mem` allocation/refcount tracking, `dumpLeaks`, `dumpLastTouchedTrace`.
- **`src/commands/`**: Command modules exporting `nameCmd` (with `Cmd` suffix) and `registerCommands(interp)`, wired into `commands/common.zig`.

## Core Invariants and Patterns

- **Inline vs boxed primitives**: `objects.Integer.new` is inline and infallible. Boxed variants (`Integer.newBoxed`) still exist, so use `objects.Integer.asInt` / `objects.Float.asFloat` rather than `Value.asInlineInt` / `asInlineFloat` when a value may be boxed.
- **Object body budget**: `Object.body_max_size` = 48, `Object.body_align` = 8 (enforced by `Object.assertValidType`). Move excess state out-of-line rather than growing the 80-byte slot.
- **Shimmering**: `Shimmerable` holds `{ original, shimmered }`. Never mutate a value inside a `Shimmerable` directly; use COW.
- **Copy-on-write mutation**: Prefer `Value.asMutableInPlace(T, det)` / `Interp.asMutableInPlace(T, val)`. In-place branch mutates and calls `owner.asHead().commitMutation()`; fallback branch duplicates (`duplicateAsType` / `duplicateAsBoxed`), mutates, and stores back. `Shimmerable.getMutable(T, det)` returns a caller-owned `*T` detached from the shim (always drop it and write it back explicitly -- `shim.current()` and `shim.consume()` do _not_ reflect it).
- **Frozen objects**: Cross-thread (`makeCrossthread()`) and hash-registered objects can never shimmer or mutate again, even at ref count 1 (`canShimmer`/`canMutate` return false).
- **String reps**: `getString()` generates via `update_string` on demand (may OOM). `Value.getStringWithBuffer` takes a `*[350]u8` stack buffer so primitives never allocate.
- **Zero-leak ownership**: Functions that allocate return owned values (caller drops). Always `errdefer` allocations before ownership transfer. When transferring a `Value` into a container inside a nested block with its own `errdefer`, null out the source variable so outer and inner `errdefer`s cannot double-free on OOM.
- **Integer casting**: Avoid `@intCast`. Prefer `std.math.cast` and `std.math` arithmetic with `Integer.overflowError` or `Interp.integerOverflowError`:
  ```zig
  const prod = std.math.mulWide(i64, a, b);
  const res = std.math.cast(usize, prod) orelse return interp.integerOverflowError(i128, prod);
  ```

### Closures, Modules, and Dispatch

- **Scope capture**: `[fn]`/`[method]` snapshot the current frame's locals into `Closure.Content.scope` (upvars resolved eagerly), chaining the frame's lexical parent via `~parent` `HashReference`. Captures are frozen at definition time.
- **Scope hashes must stay lazy**: Never hash or stringify a scope during capture or call. Identify closures (and their lexical environment) by `closure_id`, assigned on `Closure.Content` creation and copied on `duplicate`.
- **`[import]` vs `[source]`**: `[import]` runs a file in a fresh call frame whose `.signature.scope` chains to the importer's captured scope (writes shadow locally; `[return]`/`[tailcall]` rejected at top level) and returns `captureScope` of the module's bindings; extract names explicitly with `[dict assign]` or `[dict get]`. `[source]` shares the caller's frame.
- **`letrec`**: `Letrec` holds a live `scope` dict + `selected` key and re-reads `scope[selected]` on every call. `Interp.getCommand` threads `signature.letrec_scope` into callee frames so bare sibling calls stay live for mutual recursion.
- **`self::name` dispatch**: Reuses `vartypes.DictSugar`. `Interp.getCommandAndSelfParam` passes the parent dict path as the first argument (`self`) and writes mutations back like `[applymethod]`.

## Debugging

Always read the full `trace_mem` output before digging into code. `leak_check.dumpLeaks` prints a dot reachability graph plus per-object refcount history; panics and segfaults print `dumpLastTouchedTrace`.

When a long OOM sweep crashes after earlier cycles are gone from the trace log (the log panics instead of wrapping; split tests that overflow it), use `rr`:
- Record the test binary directly: `rr record ./.zig-cache/o/<hash>/zicl-test`.
- Replay with a Python script piped on stdin (not `-x`, not `-a`): `echo "source /path/to/script.py" | rr replay ~/.local/share/rr/<trace-name>`.
- Dump raw struct bytes (`x/80xb <addr>`) to spot `0xaa` undefined-memory poison bytes, then `watch -location *(unsigned long *)<addr>` and `reverse-continue` to locate the corrupting write.

## References

- Style guide (read before writing comments or new code): `.agents/style.md`
- Recipes (shimmering, COW, custom types, commands, testing): `.agents/cookbook.md`
- Public helper function index: `.agents/helpers.md`
