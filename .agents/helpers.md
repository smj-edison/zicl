# Helper function index

Public helpers in foundation files and `Interp`. Check here before writing new helpers.

## src/heap.zig

### Lifecycle and registries
- `heap.initGlobals(gpa, io, env, config)` / `deinitGlobals()` -- Init/teardown global state (idempotent).
- `heap.initThread()` / `deinitThread()` -- Init/teardown calling thread's `local_arena`.
- `heap.testStart(gpa, env)` / `testFinish()` -- Test setup/teardown (dumps leaks when `trace_mem` is on).
- `heap.dumpLastTouchedTrace(fd)` -- Dump last-touched object history (used by panic handlers).
- `heap.nativefn_registry.register(gpa, name, init_fn)` / `.get(name)` -- Lazy `LazyRegisterFn` C command registry.
- `heap.registered_hashes` -- Global `hashutil.HashRegistry`.

### Value (16B tagged union: `none`, `pointer`, `boolean`, `integer` i64, `float` f64, `interned`)
- `Value.newInt(i64)` / `newFloat(f64)` / `newBool(bool)` / `fromRep(rep)` -- Construct inline `Value` (`fromRep` asserts non-`none`).
- `Value.asOptional()` / `asPtr()` / `asType(T)` -- Conversions (`asType` matches `T.vtable`).
- `Value.asInlineInt()` / `asInlineFloat()` / `asInlineBool()` -- Inline-only accessors (prefer `objects.Integer.asInt`/`Float.asFloat` if possibly boxed).
- `Value.canMutate()` -- True if refcount 1, non-crossthread, non-hash-registered object.
- `Value.asMutableInPlace(T, det)` -- Return `?*T` if shimmerable and mutable in place, else null (COW entry point).
- `Value.duplicate()` / `duplicateAsBoxed()` / `duplicateAsType(T, det)` -- Shallow copy (deep string rep); `duplicateAsBoxed` always returns `*Object`; `duplicateAsType` duplicates and shimmers to `*T`.
- `Value.incrRefCount()` / `takeReference()` / `dropReference()` / `swap(ref, new)` / `makeCrossthread()` -- Refcount and ownership ops (no-op on primitives).
- `Value.getString()` / `getStringWithBuffer(buf)` -- String rep (`*[350]u8` buffer avoids allocating for primitives).
- `Value.equals(a, b)` / `equalsString(value, str)` -- Deep string equality with tag/hash fast paths.
- `Value.getHashNoRegister()` -- `u256` Blake3 content hash without registering (use `hashutil.quickHash` for hash tables).
- `Value.trace(fmt, args)` -- Append `trace_mem` entry.

### OptionalValue
- `OptionalValue.none`, `.isNone()`, `.isSome()`, `.asValue()`, `.fromValue(?Value)`.
- `.takeReference()`, `.dropReference()`, `.makeCrossthread()` -- No-ops on `.none`.
- `.orElse(other)`, `.orEmpty()`, `.swap(ref, new)`, `.swapWithNone(ref)`.

### InternedString and SpecialString
- `heap.InternedString.new(comptime bytes)` / `newValue(comptime bytes)` / `.asSlice()` -- Rodata string; `heap.interned_empty_string` is predefined.
- `SpecialString` (>1024B or hash-bearing): `.deinit()`, `.getHash()`, `.getCodepointLength()`, `.setCodepointLength(v)`, `.getString()`, `.incrRefCount()`, `.decrRefCount()`.

### Object (80B header + 48B align-8 inline body)
- `Object.body_max_size` (48), `Object.body_align` (8), `Object.assertValidType(T)`.
- `Object.from(T, ptr)` / `fromConst(T, ptr)` / `asType(T)` / `asTypeConst(T)` / `asValue()`.
- `Object.newObject(T)` / `newObjectUninitialized(T)` / `freeBacking()` / `deinit()`.
- `Object.canMutate()`, `Object.duplicate()`, `Object.duplicateHeadOnto(dest)`, `Object.duplicateStringOnly()`, `Object.makeCrossthread()`, `Object.enumerateStruct(ctx, info)`.
- `Object.getStringDetails()` / `getString()` / `maybeGetString()` -- String rep access (`maybeGetString` never allocates).
- `Object.setStringOwning(bytes)` / `setStringIgnoreRace(bytes)` / `setStringDuplicating(bytes)` / `setStringDuplicatingIgnoreRace(bytes)` / `setStringLocalObject(bytes)`.
- `Object.getRefCount()` / `incrRefCount()` / `takeReference()` / `dropReference()` / `swap(ref, new)`.
- `Object.commitMutation()` -- Free stale string rep after in-place mutation (asserts `canShimmer`).
- `Object.invalidateInternalRep()` -- Run vtable's `free_internal_rep`.
- `Object.getHashNoRegister()` / `getHashRegistering()` -- Content hash (`Registering` idempotently registers).
- `heap.incrRefCountOf(T, ref, is_atomic)` / `decrRefCountOf(T, ref, is_atomic)` -- Generic refcount primitives.

## src/hashutil.zig

- `hash_prepend` (`"blake3."`), `hash_postpend` (`"~"`), `hash_body_len`, `hash_token_len`, `hash_encoder`, `hash_decoder`.
- `hashBytes(bytes)` -- Blake3 `u256`.
- `parseHashReference(bytes)` -- Parse exact `blake3.<hash>~` to `?u256`.
- `scanStringForHashRefs(gpa, bytes, offset, out)` / `scanAndResolveHashRefs(gpa, bytes)` / `resolveHashRefsInner(found, out)` -- Scan/resolve hash refs (`Inner` expects caller to hold shared lock).
- `Piece.init(bytes, metadata)` / `Piece.fromObject(obj, start, end)` / `getHashesFromJoining(gpa, buf, pieces)` / `releaseResolvedHashes(gpa, hashes)` -- Compute tracked hashes across joined pieces without allocating the joined string.
- `HashRegistry`: `.getAndTakeReference(hash)`, `.register(key, obj)`, `.unregister(key, obj, is_rep)`, `.shrinkToFit()`.
- `quickHash(value)` / `cacheQuickHash(value)` -- Hash-table hash (Wyhash < 1024B, truncated Blake3 >= 1024B; `cacheQuickHash` pre-caches so `quickHash` cannot OOM).

## src/objects.zig

All object types here provide `.asHead(self) *Object`.

### Shimmerable and IterHelper
- `Shimmerable`: `.deinit()`, `.current()`, `.consume()`, `.discardChanges()`, `.takeShimmered()`, `.getString()`, `.ensureBoxed()`, `.ensureShimmerable()`, `.prepareToShimmer(T)`, `.prepareToShimmerVTable(vtable)`, `.getMutable(T, det)` (returns caller-owned detached `*T`).
- `IterHelper` (leak-graph walking): `.follow(T, name, ptr)`, `.followOptional(T, name, ptr)`, `.followValue(name, val)`, `.followValueSlice(name, vals)`, `.followOptionalValue(name, opt)`, `.followFieldSlice(T, name, fmt, vals)`, `.addField(T, name, fmt, val)`.

### Core data types
- `None`: `.new(bytes)`.
- `String`: `.new(bytes)`, `.newOwning(bytes)` (frees on error), `.newOwningNoFree(bytes)`, `.newObject(bytes)`, `.newValue(bytes)` (`""` -> interned), `.newFormatted(fmt, args)`, `.newFromEscaped(escaped)`, `.newWithCodepointLength(bytes, len)`, `.getCodepointLength(shim)`, `.shimmerFrom(det, shim)`.
- `Source`: `.new(bytes, file_name, line)`, `.newFromEscaped(escaped, file_name, line)` (caches content hash).
- `HashReference` (`blake3.<hash>~`): `.new(referent)`, `.newFromValue(val)`, `.shimmerFrom(det, shim)`, `.resolveAsDictionary(det, shim)`, `.render(hash)`.
- `Index` (int or `end?[+-]int`): `.as_end`, `.asAbsoluteIndex(len)` (returns `i65`), `.Range.fromIndexes(len, start, end)`, `.shimmerFrom(det, shim)`, `.get(det, shim)` (inline fast path), `.getRange(det, len, start, end)`.
- `Float`: `.new(f64)` (inline), `.newBoxed(f64)`, `.asFloat(val)`, `.renderFloat(f, buf)`, `.parse(det, bytes)`, `.shimmer(det, shim)`, `.get(det, shim)`.
- `Integer`: `.new(i64)` (inline, infallible), `.newBoxed(i64)`, `.asInt(val)`, `.parse(det, bytes)`, `.shimmerFrom(det, shim)`, `.overflowErrorString(det, str)`, `.overflowError(IntType, det, val)`.
- `Number` (plain union): `.getAsIntOrFloat(det, shim)`, `.asInt()`, `.asFloat()`, `.division_by_zero_message`, `.negative_denom_message`.
- `Boolean`: `.new(bool)` (inline), `.fromString(det, bytes)`, `.getFromValue(det, val)`, `.shimmerFrom(det, shim)`.
- `List`: `.new(items)`, `.newWithCapacity(items, cap)`, `.newFromShimmerables(shims)`, `.append(val)`, `.appendAssumeCapacity(val)`, `.appendAssumeCapacityOwning(val)`, `.set(idx, val)` (takes ownership of `val`, drops old), `.resolveIndex(idx)`, `.shimmerWriteback(idx, val)`, `.getRecursively(det, shim, idxs)`, `.setRecursively(det, idxs, val)`, `.shimmerFrom(det, shim)`.
- `objects.valuesToShimmerables(gpa, values)` -- Wrap `[]Value` as non-owning `[]Shimmerable`.
- Key-path carriers: `ValueSliceContext`, `ShimmerableSliceContext`.
- `Dictionary`: `.new(items)`, `.newWithCapacity(items, cap)`, `.shimmerFrom(det, shim)`, `.keyNotFoundError(det, key)`, `.getNoFollow(key)`, `.getPtrNoFollow(key)`, `.getFollowingLinks(det, shim, key)`, `.getFollowingLinksMut(det, key)`, `.put(key, val)`, `.putInner(key, val)`, `.shimmerWriteback(key, val)`, `.resolveParentDict(det)`, `.remove(det, key)`, `.flattenForKey(det, key)`, `.flattenForKeyInner(det, key)`, `.getRecursively(det, shim, ctx)`, `.putRecursively(det, ctx, val)`, `.removeRecursively(det, ctx)`, `.getKvPairs(det, arena, shim)`.

### Comptime and misc
- `enumNames(E, joiner)`, `EnumMapping(E, include_nums)`, `EnumConstructor(E, include_nums)`, `SubcommandParser(Enum, subcommands)`.
- `objects.allocPrintZ(fmt, args)` -- Allocate `[:0]u8` with `global_gpa`.
- `objects.quoteValues(gpa, items)`, `objects.interned_tilde_parent`, `objects.ErrorDetails`.

## src/evaltypes.zig

Re-exported by `Interp`: `Error`, `EvalError`, `ReturnCode` (`.fromError`, `.fromErrorUnion`, `.toError`), `ReturnCodeEnum`.
- `CommandFn`, `CCommandFn`.
- `Script.parse(det, val)`, `Script.printTokens(script)`.
- `Substitution.parse(det, val, flags)`, `Expression.parse(det, val)`, `Expression.evalNode(interp, nodes, idx)`.
- `Closure.parse(det, bytes)`, `Closure.parseArgList(det, args)`, `Closure.Content.{duplicate, deinit, getUsage}`, `Closure.{interned_name, interned_impl, interned_scope}`.
- `NativeCommand.{getUsageInfo, minArity, maxArity, multipleOf}`, `CachedNativeCommand`.
- `Letrec`: `.new(det, scope, selected)` (`scope` must be cross-thread), `.shimmerFrom(det, shim)`, `.interned_select`, `.prefix`.

## src/Tokenizer.zig and src/expr_parse.zig

- `Tokenizer`: `.init(buf, line_no)`, `.SubstFlags`, `.nextScriptToken()`, `.nextSubstToken(flags)`, `.nextListToken()`, `.nextExpressionToken()`, `.next{String,Variable,Command,BracedString,Eol,Separator,Comment,ListString,Operator,IrrationalFloat,Boolean,Number}Token()`, `.function_names`, `.boolean_mapping`, `.convertTokenizerError(gpa, err)`.
- `expr_parse`: `Parser.init(gpa, file, src, tokens)`, `.parseExpr()` -> `Parsed` (`.render`, `.renderInner`, `.enumerateStruct`), `.deinit()`, `.renderError(err, w)`, `.dump(node)`.

## src/vartypes.zig

- `setVariable`, `setVariableUpvar`, `getVariable`, `getVariableOrError`, `unsetVariable`, `ensureValidVariableType`, `badVariableNameError`, `expectErrorOrOom`.
- `VariableSlot` (`normal` / `upvar`), `VarTable` (`.create`, `.destroy`, `.count`, `.getIndex`, `.slotAt`, `.put`, `.remove`).
- `CachedLocalVar` (`.getCurrentValue`), `CachedLexicalVar`, `UpvarLink`, `VariableValue`.
- `DictSugar` (`var::key`): `.isValidDictSugar`, `.parseDictSugar`, `.shimmerAssumeValid`.

## src/regex.zig and src/commands/regex.zig

- `regex.initGlobals()` / `deinitGlobals()`, `regex.pcre2_ctx`, `regex.pcre2_match_ctx` (read via `regex.` at use site, never alias at container scope).
- `Regexp.shimmerFrom(det, shim, opts)`, `regex.doesStringMatch(det, re, bytes)`.
- `commands/regex.zig`: `regexpCmd`, `regsubCmd`, `matchToList`, `createIndexPair(start, end)` (inclusive).

## src/Capability.zig and src/capabilities.zig

- `Capability` (`<zicl://host/type/id>`): `.new(head)`, `.asHead()`, `.getBacking(Backing, det)`, `.close()`, `.shimmerFrom(det, shim)`, `.parseName(det, bytes)`, `.initGlobals(opts)` / `deinitGlobals()`, `.registry` (`.register`, `.deregister`, `.resolve`).
- `Capability.Head`: `.takeReference()`, `.dropReference()`, `.close()`, `.isClosed()`, `Head.VTable`.
- `capabilities.File`: `.open(path, mode)`, `.openDescriptor(handle)`, `.writeAll(bytes)`, `.readAll()`.
- `capabilities.Process`: `.new(stages)`, `.wait()`, `.pids(out)`, `.pipelineTerm(stages)`, `.isNormalExit(term)`, `Stage.{wait, kill}`.

## src/Interp.zig

### Results and errors
- `setResult(val)` / `setResultOwning(val)` / `setEmptyResult()` / `setResult{Integer,Float,Boolean,String,StringOwning,Formatted}`.
- `setError(val)` / `setErrorString(bytes)` / `setErrorFormatted(fmt, args)` -- Set result and return `error.EvalError`.
- `integerOverflowError(IntType, val)`, `wrapError(det, res)`, `narrowError(err)`, `narrowToEvalError(res)`.
- `nextRandomFloat()` -- PRNG `f64` in `[0, 1)`.

### Coercions and mutation
- `getInteger(shim)` / `getIntegerInPlace(ref)`, `getFloat(shim)`, `getBoolean(shim)` / `getBooleanInPlace(ref)`, `getIntOrFloatInPlace(ref)`, `getIndex(shim)`, `getList(shim)` / `getListInPlace(ref)`, `getDict(shim)` / `getDictInPlace(ref)`, `resolveHash(shim)`.
- `wrapShimmerFn(...)` / `wrapShimmerInPlaceFn(...)`.
- `asMutableInPlace(T, value)` / `duplicateAsType(T, value)` -- Interpreter-wrapped COW helpers.

### Variables, dicts, and lists (default to current call frame, report errors into interp result)
- `setVariable`, `setVariableInFrame`, `setVariableSilent`, `setVariableUpvar`, `unsetVariable`, `unsetVariableSilent`.
- `getVariable`, `getVariableInFrame`, `getVariableOrError`, `getVariableForMutation`, `getVariableForMutationInFrame`, `getVariableForMutationOrError`.
- `getDictValue`, `getMutDictValue`, `getDictValueOrError`, `getDictValueInPlace`, `getDictValueRecursively`, `getDictValueRecursivelyOrError`, `putDictValueRecursively`, `removeDictValue`, `removeDictValueRecursively`.
- `getListValueRecursively`, `setListValueRecursively`.

### Evaluation, scope, and testing
- `Interp.init(cfg)` / `deinit()`, `registerCommand(name, cmd)`.
- `evalValue(script)` / `evalValueInner(...)`, `evalTopLevel(script)`, `evalFile(filename)`, `evalExpression(val)`, `getBoolFromExpression(val)`, `evalSubstitution(val, flags)`.
- `getScript` / `getExpression` / `getClosure` / `getSubstitution` -- Cache-aware parsers.
- `getCommand(frame_idx, name, can_be_method)`, `getCommandFromValue(shim, can_be_method)`, `invokeCommand(variant, args)`, `invokeCommandMaybeMethod(args_raw)`.
- `callFrame()` / `callFrameIdx()` / `evalFrame()` / `evalFrameIdx()` / `nextCallEpoch()`, `getRelativeCallFrame(from, up)`.
- `captureScope(frame_idx)` / `captureCurrentScope()`, `setErrorStack()`, `buildErrorStack()`.
- `testRunScript`, `testExpectScriptResult`, `testExpectScriptError`.

## src/commands/common.zig

- `registerCommand(interp, name, fn, desc, min_arity, max_arity)`.
- `registerSafeCoreCommands(interp)` / `registerCoreCommands(interp)`.
- `testStart(ta)` / `testStartSafe(ta)` / `testFinish(&interp)`.

## src/memutil.zig

- `RingBufferAllocator`: `.init(buf)`, `.allocator()`.
- `ScopedArena`: `.init(child)`, `.deinit()`, `.allocator()`, `.queryCapacity()`, `.takeSnapshot()` (`extern struct`), `.restore(snap)`, `.cascadeFreeSegments(start)`.
- `IndexedMemoryPool(Item)`: `.initWithCapacity`, `.create`, `.createAssumeCapacity`, `.clearRetainingCapacity`, `.destroy`, `.deinit`, `.dumpLeaked`.
- `LruCache(K, V, Ctx)`: `.initWithCapacity`, `.deinit`, `.get`, `.getPtr`, `.put` (returns evicted), `.valueIterator`, `.clearRetainingCapacity`.
- `StructIterator` / `GraphWalker` (`.empty`, `.promote(arena)`) -- Leak-graph walker.
- `expectErrorOrOom(expected, actual)`, `OomTesting`, `checkAllocationFailures(mode, func, args)`.
- String hash context: `.hash(s)` (Wyhash), `.eql(a, b)`.

## src/strutil.zig

- `checkAllAscii(bytes, pred)`, `isGraph(c)`, `isPunct(c)`, `hexDigitValue(c)`, `isHexDigit(c)`.
- `encodeCodepoint(cp, buf)`, `toTitle`, `toUpper`, `toLower`, `compare(a, b, up_to_cp, ci)`.
- `cpIndex{,Utf8,Ascii}(str, idx)`, `codepointLength(str)`, `strlen{Utf8,Ascii}(str)`, `findCodepoint(str, cp)`.
- `trimLeft(str, chars)`, `trimRight(str, chars)`, `charsetMatch(pat, cp, flags)`, `globMatch(pat, str, ci)`.
- `findFirstOccurrence(needle, hay, cp_idx)`, `findLastOccurrence(needle, hay)`, `findLastOccurrenceBounded(needle, hay, max_byte)`.
- `parseInt(bytes)`, `removeEscaping(src, dest)`.
- `QuotingType`, `calculateNeededQuotingType(str)`, `quoteSize(type, len)`, `quoteString(type, src, dest, esc_pound)`, `quoteStrings(gpa, items)`.
- `Iterator`: `.init(bytes)`, `.next()`, `.peek()`, `.prev()`.

## src/ioutil.zig and src/leak_check.zig

- `ioutil`: `local_stdout_fd`, `local_stderr_fd` (threadlocal overrides), `getStdout()`, `getStderr()`, `debug(fmt, args)`.
- `leak_check`: `initThread()`, `deinitThread()`, `deinit()`, `dupeForTrace(bytes)`, `globalTrace(ptr, info)`, `captureLeaks()`, `dumpLeaks()`, `dumpLastTouchedTrace(fd)`, `checkCrossthreadInvariant()`, `dumpCrossthreadCheck()` (callable from gdb).
