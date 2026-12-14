---
name: find-repetition
description: Scan file(s) for repeated code patterns and suggest helpers to encapsulate them
argument-hint: <file or glob>
---

Scan $ARGUMENTS for two kinds of issues:

## 1. Repeated constructs worth extracting

Flag structural repetition worth extracting (3+ occurrences, or 2 complex ones). Show locations, explain the shared logic, and suggest a signature. Skip trivial one-liners and coincidental similarity.

## 2. Manual reimplementations of existing helpers

Read `.agents/helpers.md` first, then flag code that reimplements an existing helper:
- **Shimmer/coercion boilerplate** -- Manual `ErrorDetails` + `shimmerFrom` + `wrapError` when `interp.getInteger`, `getFloat`, `getBoolean`, `getIndex`, `getList`, `getDict`, `getIntOrFloatInPlace`, or `resolveHash` already exists.
- **COW / mutation boilerplate** -- Manual `canMutate` + duplicate + shimmer when `interp.asMutableInPlace` / `duplicateAsType` or `Value.asMutableInPlace` / `duplicateAsType` exists.
- **Dict/list access** -- Manual lookups or recursion when `Interp.getDictValue*`, `putDictValueRecursively`, `removeDictValue*`, or `getListValueRecursively`/`setListValueRecursively` handles shimmer and errors.
- **List/string construction** -- Collecting `shim.current()` into a slice instead of `List.newFromShimmerables`, or `std.fmt.allocPrintSentinel` instead of `objects.allocPrintZ` / `String.newFormatted`.
- **Ref-count dance** -- Manual `incrRefCount`/`dropReference` when `takeReference()` or `Value.swap` / `OptionalValue.swap` expresses it directly.
- **Index/range math** -- Manual index arithmetic instead of `Index.asAbsoluteIndex`, `Index.Range.fromIndexes`, or `Index.getRange`.
- **Expressions and scope** -- Manual parsing/capture instead of `evalExpression`, `getBoolFromExpression`, `captureScope`, or `captureCurrentScope`.

For each match, report: helper name, file:lines, one-line summary, and a brief before/after sketch. Only flag clearly equivalent simplifications.
