/* C API smoke test for libzicl.
 *
 * Linked against the combined libzicl archive and run from `zig build
 * test-c-api`. Exercises the C surface end-to-end: the header must compile and
 * the export signatures must link. It is not a behavior test (the Zig suite
 * covers semantics); it is a regression net for the C ABI, which nothing else
 * in `zig build test` touches.
 *
 * Covers lifecycle, strings, interned strings, reference counting, numbers,
 * shimmerables, the list and dict copy-on-write APIs (both branches), list
 * indexing, and the shimmerable discard path. */

#include "libzicl.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Fail fast: print the failing condition and abort, so a `zig build test-c-api`
 * failure points at the first broken contract. */
#define CHECK(cond)                                                  \
    do {                                                             \
        if (!(cond)) {                                               \
            fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #cond);  \
            abort();                                                 \
        }                                                            \
    } while (0)

/* Read list item `index` back as a long, via the shimmerable coercion path. */
static long item_as_long(Zicl_Val list, int index) {
    Zicl_Shim list_shim = Zicl_NewShim(list);
    Zicl_OptVal ov;
    if (Zicl_ShimListItem(NULL, &list_shim, index, &ov) != ZICL_OK) {
        Zicl_ShimDiscardChanges(&list_shim);
        return -999998;
    }
    if (Zicl_IsNone(ov)) {
        Zicl_ShimDiscardChanges(&list_shim);
        return -999999;
    }
    Zicl_Shim item_shim = Zicl_NewShim(Zicl_Unwrap(ov));
    long n = -888888;
    if (Zicl_GetLong(NULL, &item_shim, &n) != ZICL_OK) {
        Zicl_ShimDiscardChanges(&item_shim);
        Zicl_ShimDiscardChanges(&list_shim);
        return -777777;
    }
    Zicl_ShimDiscardChanges(&item_shim);
    Zicl_ShimDiscardChanges(&list_shim);
    return n;
}

/* Exercises ZICL_TRY + Zicl_WrapError inside a C command: parses arg 1 as a
 * long and doubles it, moving any parse error onto `interp`. */
static int double_cmd(Zicl_Interp *interp, int argc, Zicl_Shim *argv) {
    (void)argc;
    Zicl_RetCode status = ZICL_OK;
    Zicl_ErrDet det = ZICL_ERR_DET_INIT;
    long n = 0;
    ZICL_TRY(status, Zicl_WrapError(interp, &det, Zicl_GetLong(&det, &argv[1], &n)));
    return Zicl_SetResultLong(interp, n * 2);
}

/* Custom det-based helper exercising Zicl_FailFormatted / Zicl_FailInterned. */
static Zicl_RetCode require_positive(Zicl_ErrDet *det, long n) {
    if (n == 0) return Zicl_FailInterned(det, "must not be zero");
    if (n < 0) return Zicl_FailFormatted(det, "expected positive, got %ld", n);
    return ZICL_OK;
}

/* Reports the name of the closure currently executing (or "(none)" at the
 * top level / inside an anonymous closure) as the result. */
static int whoami_cmd(Zicl_Interp *interp, int argc, Zicl_Shim *argv) {
    (void)argc;
    (void)argv;
    Zicl_OptVal name = Zicl_GetClosureNameBeingEvaluated(interp);
    if (Zicl_IsNone(name)) {
        Zicl_Val none_marker;
        if (Zicl_NewString(&none_marker, "(none)", -1) != ZICL_OK) return ZICL_OOM;
        Zicl_SetResult(interp, none_marker);
        Zicl_DropRef(none_marker);
    } else {
        Zicl_SetResult(interp, Zicl_Unwrap(name));
    }
    return ZICL_OK;
}

/* A command that asks the interpreter to stop. The check in evalObjectInner
 * fires at the next command boundary, so the script never reaches the command
 * after this one. */
static int stop_cmd(Zicl_Interp *interp, int argc, Zicl_Shim *argv) {
    (void)argc;
    (void)argv;
    Zicl_RequestStop(interp);
    return ZICL_OK;
}

/* ---- Custom native object types ----
 * Two vtables: Point2D fits inline (well under ZICL_OBJECT_BODY_MAX_SIZE),
 * BigStruct doesn't and boxes itself, entirely at this (C) layer -- Zicl's
 * Object code treats both exactly the same, as 48 opaque bytes. */

typedef struct { double x, y; } Point2D;

static Zicl_Obj *point2d_duplicate(const Zicl_Obj *src);
static void point2d_free_internal_rep(Zicl_Obj *obj);
static int point2d_update_string(Zicl_Obj *obj);

static const Zicl_ObjVTable point2d_vtable = {
    .is_c_vtable = true,
    .name = "Point2D",
    .duplicate = point2d_duplicate,
    .free_internal_rep = point2d_free_internal_rep,
    .update_string = point2d_update_string,
    .make_crossthread = Zicl_NoopMakeCrossthread,
    .enumerate_struct = NULL,
};

static Zicl_Obj *point2d_duplicate(const Zicl_Obj *src) {
    void *body;
    Zicl_Obj *obj = Zicl_NewObj(&point2d_vtable, sizeof(Point2D), &body);
    if (!obj) return NULL;
    memcpy(body, Zicl_ObjBodyConst(src), sizeof(Point2D));
    return obj;
}
static void point2d_free_internal_rep(Zicl_Obj *obj) { (void)obj; }
static int point2d_update_string(Zicl_Obj *obj) {
    const Point2D *p = (const Point2D *)Zicl_ObjBodyConst(obj);
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "%.1f %.1f", p->x, p->y);
    return Zicl_SetObjectString(obj, buf, len);
}

/* Unrelated to Point2D; never instantiated, only used by address, to check
 * that Zicl_AsObj distinguishes types by vtable identity rather than by
 * structural shape. */
static const Zicl_ObjVTable other_vtable = {
    .is_c_vtable = true,
    .name = "Other",
    .duplicate = NULL,
    .free_internal_rep = NULL,
    .update_string = NULL,
    .make_crossthread = Zicl_NoopMakeCrossthread,
    .enumerate_struct = NULL,
};

/* Bigger than ZICL_OBJECT_BODY_MAX_SIZE, so its body is a BigStruct* to a
 * separately malloc'd copy, rather than a BigStruct. sizeof(BigStruct*) is
 * what gets passed to Zicl_NewObj, not sizeof(BigStruct). */
typedef struct { char payload[128]; } BigStruct;

static Zicl_Obj *bigstruct_duplicate(const Zicl_Obj *src);
static void bigstruct_free_internal_rep(Zicl_Obj *obj);

static const Zicl_ObjVTable bigstruct_vtable = {
    .is_c_vtable = true,
    .name = "BigStruct",
    .duplicate = bigstruct_duplicate,
    .free_internal_rep = bigstruct_free_internal_rep,
    .update_string = NULL,
    .make_crossthread = Zicl_NoopMakeCrossthread,
    .enumerate_struct = NULL,
};

static Zicl_Obj *bigstruct_duplicate(const Zicl_Obj *src) {
    void *body;
    Zicl_Obj *obj = Zicl_NewObj(&bigstruct_vtable, sizeof(BigStruct *), &body);
    if (!obj) return NULL;
    BigStruct *copy = (BigStruct *)malloc(sizeof(BigStruct));
    if (!copy) return NULL;
    BigStruct *src_data = *(BigStruct **)Zicl_ObjBodyConst(src);
    memcpy(copy, src_data, sizeof(BigStruct));
    *(BigStruct **)body = copy;
    return obj;
}
static void bigstruct_free_internal_rep(Zicl_Obj *obj) {
    free(*(BigStruct **)Zicl_ObjBody(obj));
}

/* A plain (non-Zicl_Val, non-Object) nested struct, reached via
 * Zicl_StructWalkerFollowStruct. Its enumerate_struct receives `node` as
 * exactly the pointer FollowStruct was given -- no Object wraps it, so
 * nothing to unwrap, unlike Wrapper's own (top-level) enumerate_struct
 * below. */
typedef struct { int tag; } Inner;

static int inner_enumerate_struct(Zicl_StructWalker *ctx, const void *node) {
    const Inner *inner = (const Inner *)node;
    char buf[32];
    snprintf(buf, sizeof(buf), "%d", inner->tag);
    return Zicl_StructWalkerAddField(ctx, "tag", buf);
}

/* Exercises all three Zicl_StructWalker functions from one enumerate_struct:
 * a plain nested struct (FollowStruct), a field that's itself a Zicl_Val
 * (FollowValue), and (inside inner_enumerate_struct) a plain scalar field
 * (AddField). */
typedef struct {
    Inner inner;
    Zicl_Val label;
} Wrapper;

static Zicl_Obj *wrapper_duplicate(const Zicl_Obj *src);
static void wrapper_free_internal_rep(Zicl_Obj *obj);
static int wrapper_enumerate_struct(Zicl_StructWalker *ctx, const void *node);

static const Zicl_ObjVTable wrapper_vtable = {
    .is_c_vtable = true,
    .name = "Wrapper",
    .duplicate = wrapper_duplicate,
    .free_internal_rep = wrapper_free_internal_rep,
    .update_string = NULL,
    .make_crossthread = Zicl_NoopMakeCrossthread,
    .enumerate_struct = wrapper_enumerate_struct,
};

static Zicl_Obj *wrapper_duplicate(const Zicl_Obj *src) {
    void *body;
    Zicl_Obj *obj = Zicl_NewObj(&wrapper_vtable, sizeof(Wrapper), &body);
    if (!obj) return NULL;
    const Wrapper *src_w = (const Wrapper *)Zicl_ObjBodyConst(src);
    Wrapper *dst_w = (Wrapper *)body;
    dst_w->inner = src_w->inner;
    dst_w->label = Zicl_Ref(src_w->label);
    return obj;
}
static void wrapper_free_internal_rep(Zicl_Obj *obj) {
    Wrapper *w = (Wrapper *)Zicl_ObjBody(obj);
    Zicl_DropRef(w->label);
}
static int wrapper_enumerate_struct(Zicl_StructWalker *ctx, const void *node) {
    /* Top-level: `node` is the Zicl_Obj* itself (see Zicl_EnumerateStructFn's
     * docs), so unwrap it the same way duplicate/free_internal_rep do. */
    Zicl_Obj *obj = (Zicl_Obj *)node;
    const Wrapper *w = (const Wrapper *)Zicl_ObjBodyConst(obj);
    int rc = Zicl_StructWalkerFollowStruct(ctx, "inner", &w->inner, "Inner", inner_enumerate_struct);
    if (rc != ZICL_OK) return rc;
    return Zicl_StructWalkerFollowValue(ctx, "label", w->label);
}

int main(void) {
    CHECK(Zicl_InitGlobals(NULL) == ZICL_OK);
    CHECK(Zicl_InitThread() == ZICL_OK);
    Zicl_Interp *interp = Zicl_CreateInterp();
    CHECK(interp != NULL);

    /* Source info is always present on a frame; the root frame defaults to
     * 1:1 with no file name. Borrowed from the frame, not owned. */
    {
        const Zicl_Source *info = Zicl_CurrentEvalFrameSourceInfo(interp);
        CHECK(info != NULL);
        CHECK(info->line == 1 && info->column == 1);
        CHECK(Zicl_IsNone(info->file_name));
        CHECK(Zicl_EvalFrameSourceInfo(interp, 0) == info);
    }

    /* Strings and reference counting. */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "hello", 5) == ZICL_OK);
        CHECK(Zicl_RefCount(s) == 1);  /* heap String object */
        Zicl_Val borrowed = Zicl_Ref(s);
        CHECK(Zicl_RefCount(s) == 2);
        Zicl_DropRef(borrowed);
        CHECK(Zicl_RefCount(s) == 1);
        CHECK(Zicl_GetString(s, NULL) != NULL);
        Zicl_DropRef(s);
    }

    /* Duplicate: a fresh owned copy. For a heap string it produces a distinct
     * object with its own refcount; for an inline integer it returns the same
     * value (no object). Everything is a string, so the copy compares equal. */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "hello", 5) == ZICL_OK);
        Zicl_Val d;
        CHECK(Zicl_Duplicate(s, &d) == ZICL_OK);
        CHECK(Zicl_RefCount(d) == 1);  /* independent copy */
        int eq = 0;
        CHECK(Zicl_Equals(d, s, &eq) == ZICL_OK && eq == 1);
        Zicl_DropRef(d);
        Zicl_DropRef(s);

        /* Primitives carry no object, so duplicate is infallible and identity. */
        Zicl_Val n = Zicl_NewLong(7);
        Zicl_Val nd;
        CHECK(Zicl_Duplicate(n, &nd) == ZICL_OK);
        CHECK(nd.raw.integer.value == 7);
        Zicl_DropRef(nd);  /* no-op for a primitive */
    }

    /* DuplicateAsBoxed: same copy semantics as Zicl_Duplicate, but the result
     * is always a heap object -- primitives come back boxed. */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "hello", 5) == ZICL_OK);
        Zicl_Obj *sd = Zicl_DuplicateAsBoxed(s);
        CHECK(sd != NULL);
        CHECK(sd != Zicl_AsObj(s));  /* independent copy, not the same object */
        Zicl_Val sdv = Zicl_BoxObject(sd);
        CHECK(Zicl_RefCount(sdv) == 1);
        int eq = 0;
        CHECK(Zicl_Equals(sdv, s, &eq) == ZICL_OK && eq == 1);
        Zicl_DropRef(sdv);
        Zicl_DropRef(s);

        /* An inline integer boxes into a fresh Integer object; the original
         * stays inline. Everything is a string, so they compare equal. */
        Zicl_Val n = Zicl_NewLong(7);
        Zicl_Obj *nb = Zicl_DuplicateAsBoxed(n);
        CHECK(nb != NULL);
        Zicl_Val nbv = Zicl_BoxObject(nb);
        CHECK(Zicl_RefCount(nbv) == 1);
        CHECK(Zicl_AsObj(n) == NULL);
        eq = 0;
        CHECK(Zicl_Equals(nbv, n, &eq) == ZICL_OK && eq == 1);
        CHECK(strcmp(Zicl_GetString(nbv, NULL), "7") == 0);
        Zicl_DropRef(nbv);
    }

    /* ReleaseArrayItems: frees a mix of heap objects and inline values. */
    {
        Zicl_Val argv[3];
        CHECK(Zicl_NewString(&argv[0], "a", 1) == ZICL_OK);
        argv[1] = Zicl_NewLong(2);       /* inline, no object */
        CHECK(Zicl_NewString(&argv[2], "c", 1) == ZICL_OK);
        Zicl_DropRefArrayItems(argv, 3);
        /* No leak: Zicl_LeakCheckAll at the end of main catches anything
         * still alive. */
    }

    /* Interned string: zero-copy wrap of a static buffer. */
    {
        static const char lit[] = "world";
        Zicl_Val iv = Zicl_InternStr(lit);
        CHECK(Zicl_RefCount(iv) == 0);  /* inline, no heap object */
        int len = -1;
        const char *got = Zicl_GetString(iv, &len);
        CHECK(got != NULL && len == 5 && strcmp(got, "world") == 0);
        /* "world" (interned) equals "world" (heap string): everything is a string. */
        Zicl_Val h;
        CHECK(Zicl_NewString(&h, "world", 5) == ZICL_OK);
        int eq = 0;
        CHECK(Zicl_Equals(iv, h, &eq) == ZICL_OK && eq == 1);
        Zicl_DropRef(h);
        /* No DecrRefCount: interned carries no object reference. */
    }

    /* Canonical empty string: shared with the Zig side, so it is
     * pointer-identical to the value Zicl_NewString produces for length 0. */
    {
        Zicl_Val empty;
        CHECK(Zicl_NewString(&empty, "", 0) == ZICL_OK);
        CHECK(Zicl_QuickEquals(Zicl_EmptyVal, empty));
        CHECK(Zicl_RefCount(Zicl_EmptyVal) == 0);
        int len = -1;
        CHECK(Zicl_GetString(Zicl_EmptyVal, &len) != NULL && len == 0);
        Zicl_DropRef(empty);  /* no-op: interned carries no object reference */
    }

    /* Cross-thread marking: a marked object can no longer be mutated in place. */
    {
        Zicl_List *list = Zicl_NewList(NULL, 0);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(1)) == ZICL_OK);
        Zicl_Val lv = Zicl_BoxList(list);
        Zicl_MakeCrossthread(lv);
        Zicl_List *ml = NULL;
        CHECK(Zicl_AsListMut(NULL, lv, &ml) == ZICL_OK);
        CHECK(ml == NULL);  /* cross-thread: cannot mutate in place */
        Zicl_DropRef(lv);
    }

    /* Value equality (compares by string representation, across types). */
    {
        Zicl_Val a = Zicl_NewLong(5);
        Zicl_Val b = Zicl_NewLong(5);
        Zicl_Val c = Zicl_NewLong(6);
        int eq = -1;
        CHECK(Zicl_Equals(a, b, &eq) == ZICL_OK && eq == 1);  /* int == int */
        CHECK(Zicl_Equals(a, c, &eq) == ZICL_OK && eq == 0);  /* int != int */

        Zicl_Val s5, shi;
        CHECK(Zicl_NewString(&s5, "5", 1) == ZICL_OK);
        CHECK(Zicl_NewString(&shi, "hi", 2) == ZICL_OK);
        /* "5" (string) equals 5 (int): everything is a string. */
        CHECK(Zicl_Equals(s5, a, &eq) == ZICL_OK && eq == 1);
        CHECK(Zicl_Equals(shi, a, &eq) == ZICL_OK && eq == 0);
        Zicl_DropRef(s5);
        Zicl_DropRef(shi);
    }

    /* Numbers: inline constructors, shimmerable coercions, and NoShimmer parsers. */
    {
        CHECK(Zicl_NewLong(42).raw.integer.value == 42);
        CHECK(Zicl_NewDouble(3.5).raw.float_val.value == 3.5);
        CHECK(Zicl_NewBool(true).raw.boolean.value);
        Zicl_Shim shim = Zicl_NewShim(Zicl_NewLong(7));
        long n = 0;
        CHECK(Zicl_GetLong(NULL, &shim, &n) == ZICL_OK);
        CHECK(n == 7);

        int vi = 0;
        long vl = 0;
        double vd = 0.0;
        int vb = 0;
        CHECK(Zicl_GetIntNoShimmer(NULL, Zicl_InternStr("12"), &vi) == ZICL_OK && vi == 12);
        CHECK(Zicl_GetLongNoShimmer(NULL, Zicl_InternStr("34"), &vl) == ZICL_OK && vl == 34);
        CHECK(Zicl_GetDoubleNoShimmer(NULL, Zicl_InternStr("2.5"), &vd) == ZICL_OK && vd == 2.5);
        CHECK(Zicl_GetBooleanNoShimmer(NULL, Zicl_InternStr("true"), &vb) == ZICL_OK && vb == 1);
    }

    /* ErrDet: direct capture, NULL (silent), Zicl_WrapError, ZICL_TRY,
     * Zicl_GetInt overflow, Zicl_ErrDetSet*, and Zicl_Fail* helpers. */
    {
        Zicl_ErrDet det = ZICL_ERR_DET_INIT;
        Zicl_Shim bad = Zicl_NewShim(Zicl_InternStr("not-a-number"));
        long n = 0;
        CHECK(Zicl_GetLong(&det, &bad, &n) == ZICL_ERR);
        CHECK(Zicl_IsSome(det.message));
        CHECK(strstr(Zicl_ErrDetMessage(&det), "not-a-number") != NULL);
        Zicl_ErrDetClear(&det);
        CHECK(Zicl_IsNone(det.message));
        CHECK(det.index == ZICL_NO_INDEX);

        /* NULL skips allocating an error message. */
        CHECK(Zicl_GetLong(NULL, &bad, &n) == ZICL_ERR);

        /* Zicl_GetInt overflow populates det.message. */
        Zicl_Shim huge = Zicl_NewShim(Zicl_NewLong((int64_t)1 << 40));
        int small_i = 0;
        CHECK(Zicl_GetInt(&det, &huge, &small_i) == ZICL_ERR);
        CHECK(Zicl_IsSome(det.message));
        CHECK(strstr(Zicl_ErrDetMessage(&det), "too big") != NULL);
        Zicl_ErrDetClear(&det);

        /* Zicl_WrapError transfers the error onto `interp` and clears `det`. */
        CHECK(Zicl_WrapError(interp, &det, Zicl_GetLong(&det, &bad, &n)) == ZICL_ERR);
        CHECK(Zicl_IsNone(det.message));
        const char *res = Zicl_String(Zicl_GetResult(interp));
        CHECK(res != NULL && strstr(res, "not-a-number") != NULL);

        /* Zicl_WrapError leaves `interp` untouched when `det` is empty (e.g.
         * an interp-level error mixed into the same command). */
        CHECK(Zicl_WrapError(interp, &det, Zicl_SetErrorString(interp, "direct", -1)) == ZICL_ERR);
        CHECK(strcmp(Zicl_String(Zicl_GetResult(interp)), "direct") == 0);

        /* ZICL_TRY + Zicl_WrapError inside a registered command. */
        CHECK(Zicl_CreateCommand(interp, "c_double", double_cmd, "value", 1, 1) == ZICL_OK);
        CHECK(Zicl_Eval(interp, "c_double 21") == ZICL_OK);
        CHECK(strcmp(Zicl_String(Zicl_GetResult(interp)), "42") == 0);
        CHECK(Zicl_Eval(interp, "c_double nope") == ZICL_ERR);
        CHECK(strstr(Zicl_String(Zicl_GetResult(interp)), "nope") != NULL);

        /* Custom det helpers: interned, formatted, string, and NULL sink. */
        CHECK(require_positive(&det, 1) == ZICL_OK);
        CHECK(require_positive(&det, 0) == ZICL_ERR);
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "must not be zero") == 0);
        Zicl_ErrDetClear(&det);
        CHECK(require_positive(&det, -5) == ZICL_ERR);
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "expected positive, got -5") == 0);
        Zicl_ErrDetClear(&det);
        CHECK(require_positive(NULL, -5) == ZICL_ERR);
        CHECK(Zicl_FailString(&det, "hello world", 5) == ZICL_ERR);
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "hello") == 0);
        Zicl_ErrDetClear(&det);

        /* Direct Zicl_ErrDetSet* helpers (return ZICL_OK / void). */
        Zicl_ErrDetSetInterned(&det, "static err");
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "static err") == 0);
        Zicl_ErrDetClear(&det);
        CHECK(Zicl_ErrDetSetString(&det, "abcde", 3) == ZICL_OK);
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "abc") == 0);
        Zicl_ErrDetClear(&det);
        CHECK(Zicl_ErrDetSetFormatted(&det, "code=%d msg=%s", 42, "bad") == ZICL_OK);
        CHECK(strcmp(Zicl_ErrDetMessage(&det), "code=42 msg=bad") == 0);
        Zicl_ErrDetClear(&det);
    }

    /* List copy-on-write: in-place branch (uniquely owned, no copy). */
    {
        Zicl_List *list = Zicl_NewList(NULL, 0);
        CHECK(list != NULL);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(1)) == ZICL_OK);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(2)) == ZICL_OK);
        CHECK(Zicl_ListLength(list) == 2);

        Zicl_Val lv = Zicl_BoxList(list);
        Zicl_List *ml = NULL;
        CHECK(Zicl_AsListMut(NULL, lv, &ml) == ZICL_OK);
        CHECK(ml != NULL);  /* in place: no copy */
        uint32_t rc_before = Zicl_RefCount(lv);
        CHECK(Zicl_ListAppend(ml, Zicl_NewLong(3)) == ZICL_OK);
        CHECK(Zicl_RefCount(lv) == rc_before);  /* same object */
        CHECK(Zicl_ListLength(ml) == 3);
        Zicl_DropRef(lv);
    }

    /* List copy-on-write: dup branch (shared, copy once, batch, write back). */
    {
        Zicl_List *list = Zicl_NewList(NULL, 0);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(10)) == ZICL_OK);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(20)) == ZICL_OK);
        Zicl_Val lv = Zicl_BoxList(list);
        Zicl_Val shared = Zicl_Ref(lv);  /* refcount 2 */

        Zicl_List *ml = NULL;
        CHECK(Zicl_AsListMut(NULL, shared, &ml) == ZICL_OK);
        CHECK(ml == NULL);  /* shared: must dup */
        CHECK(Zicl_DupAsList(NULL, shared, &ml) == ZICL_OK);
        CHECK(ml != NULL);
        CHECK(Zicl_ListLength(ml) == 2);

        /* Batch two appends behind the single copy. */
        CHECK(Zicl_ListAppend(ml, Zicl_NewLong(30)) == ZICL_OK);
        CHECK(Zicl_ListAppend(ml, Zicl_NewLong(40)) == ZICL_OK);
        CHECK(Zicl_ListLength(ml) == 4);
        CHECK(Zicl_ListLength(list) == 2);  /* original untouched */

        /* Commit: release the old shared value, store the new list. */
        ZICL_SWAP(&shared, Zicl_BoxList(ml));
        CHECK(item_as_long(shared, 3) == 40);
        Zicl_DropRef(shared);  /* the new copy */
        Zicl_DropRef(lv);       /* the original, now refcount 1 */
    }

    /* List set/get and out-of-range handling. */
    {
        Zicl_List *list = Zicl_NewList(NULL, 0);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(100)) == ZICL_OK);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(200)) == ZICL_OK);
        Zicl_Val v = Zicl_NewLong(999);
        CHECK(Zicl_ListSet(list, 0, v) == ZICL_OK);  /* takes ownership of v */
        Zicl_Val v2 = Zicl_NewLong(555);
        CHECK(Zicl_ListSet(list, 5, v2) == ZICL_ERR);  /* out of range */

        Zicl_Val lv = Zicl_BoxList(list);
        CHECK(item_as_long(lv, 0) == 999);
        CHECK(item_as_long(lv, 1) == 200);

        /* ShimmerToList + ListItems, plus ShimListItem out-of-range checks. */
        Zicl_Shim shim = Zicl_NewShim(lv);
        const Zicl_List *as_list = NULL;
        CHECK(Zicl_ShimmerToList(NULL, &shim, &as_list) == ZICL_OK);
        CHECK(as_list != NULL && Zicl_ListLength(as_list) == 2);
        CHECK(Zicl_ListItems(as_list)[0].raw.integer.value == 999);

        Zicl_OptVal out;
        CHECK(Zicl_ShimListItem(NULL, &shim, 1, &out) == ZICL_OK);
        CHECK(!Zicl_IsNone(out));
        CHECK(Zicl_ShimListItem(NULL, &shim, 9, &out) == ZICL_OK);
        CHECK(Zicl_IsNone(out));
        CHECK(Zicl_ShimListItem(NULL, &shim, -1, &out) == ZICL_OK);
        CHECK(Zicl_IsNone(out));

        /* DiscardChanges rolls back any shimmered duplicate. */
        Zicl_ShimDiscardChanges(&shim);

        Zicl_DropRef(lv);
    }

    /* NewList from an array borrows the inputs. */
    {
        Zicl_Val in[2] = { Zicl_NewLong(7), Zicl_NewLong(8) };
        Zicl_List *list = Zicl_NewList(in, 2);
        CHECK(list != NULL);
        CHECK(Zicl_ListLength(list) == 2);
        Zicl_Val lv = Zicl_BoxList(list);
        CHECK(item_as_long(lv, 0) == 7);
        Zicl_DropRef(lv);
    }

    /* BorrowList: a list handle borrowed as a second handle to the same object,
     * refcount incremented. The two handles are independent references, so each
     * must be released once. Zicl_BoxList is used only as a transient view to
     * feed the value-typed accessors; it does not change the refcount. */
    {
        Zicl_List *list = Zicl_NewList(NULL, 0);
        CHECK(Zicl_ListAppend(list, Zicl_NewLong(1)) == ZICL_OK);
        Zicl_List *bv = Zicl_RefList(list);  /* refcount 2 */
        CHECK(Zicl_RefCount(Zicl_BoxList(bv)) == 2);
        CHECK(Zicl_RefCount(Zicl_BoxList(list)) == 2);  /* same object */
        int eq = 0;
        CHECK(Zicl_Equals(Zicl_BoxList(bv), Zicl_BoxList(list), &eq) == ZICL_OK && eq == 1);
        Zicl_DropRefList(bv);
        CHECK(Zicl_RefCount(Zicl_BoxList(list)) == 1);
        Zicl_DropRefList(list);
    }

    /* List shimmer writeback: replace an item in place with a shimmered form of
     * the same string rep, so the list's cached string rep is preserved (the
     * second Zicl_GetString returns the same pointer as the first). Distinct
     * from the ZICL_SWAP dup-branch commit. */
    {
        Zicl_Val in[1] = { Zicl_NewLong(5) };
        Zicl_List *list = Zicl_NewList(in, 1);
        Zicl_Val lv = Zicl_BoxList(list);
        int len = -1;
        const char *s1 = Zicl_GetString(lv, &len);
        CHECK(s1 != NULL && len == 1 && s1[0] == '5');
        CHECK(Zicl_ListShimmerWriteback(list, 0, Zicl_NewLong(5)) == ZICL_OK);
        int len2 = -1;
        const char *s2 = Zicl_GetString(lv, &len2);
        CHECK(s2 == s1);  /* string rep not regenerated */
        CHECK(Zicl_ListShimmerWriteback(list, 5, Zicl_NewLong(5)) == ZICL_ERR);  /* out of range */
        Zicl_DropRef(lv);
    }

    /* Dict copy-on-write: in-place branch (uniquely owned, no copy). */
    {
        Zicl_Val kv[2] = { Zicl_NewLong(1), Zicl_NewLong(11) };
        Zicl_Dict *dict = Zicl_NewDict(kv, 2);
        CHECK(dict != NULL);
        CHECK(Zicl_DictLength(dict) == 2);

        Zicl_Val dv = Zicl_BoxDict(dict);
        Zicl_Dict *md = NULL;
        CHECK(Zicl_AsDictMut(NULL, dv, &md) == ZICL_OK);
        CHECK(md != NULL);  /* in place: no copy */
        CHECK(Zicl_DictPut(md, Zicl_NewLong(2), Zicl_NewLong(22)) == ZICL_OK);
        CHECK(Zicl_DictLength(md) == 4);

        Zicl_Val k1 = Zicl_NewLong(1);
        Zicl_Shim dv_shim = Zicl_NewShim(dv);
        Zicl_OptVal got;
        CHECK(Zicl_ShimDictGet(NULL, &dv_shim, k1, &got) == ZICL_OK);
        CHECK(!Zicl_IsNone(got));
        Zicl_ShimDiscardChanges(&dv_shim);
        Zicl_DropRef(k1);
        Zicl_DropRef(dv);
    }

    /* Dict copy-on-write: dup branch (shared, copy once, write back). */
    {
        Zicl_Val kv[2] = { Zicl_NewLong(10), Zicl_NewLong(100) };
        Zicl_Dict *dict = Zicl_NewDict(kv, 2);
        Zicl_Val dv = Zicl_BoxDict(dict);
        Zicl_Val shared = Zicl_Ref(dv);  /* refcount 2 */

        Zicl_Dict *md = NULL;
        CHECK(Zicl_AsDictMut(NULL, shared, &md) == ZICL_OK);
        CHECK(md == NULL);  /* shared: must dup */
        CHECK(Zicl_DupAsDict(NULL, shared, &md) == ZICL_OK);
        CHECK(md != NULL);
        CHECK(Zicl_DictPut(md, Zicl_NewLong(20), Zicl_NewLong(200)) == ZICL_OK);
        CHECK(Zicl_DictLength(md) == 4);
        CHECK(Zicl_DictLength(dict) == 2);  /* original untouched */

        /* Commit: release the old shared value, store the new dict. */
        ZICL_SWAP(&shared, Zicl_BoxDict(md));
        Zicl_Val k20 = Zicl_NewLong(20);
        Zicl_Shim shared_shim = Zicl_NewShim(shared);
        Zicl_OptVal got;
        CHECK(Zicl_ShimDictGet(NULL, &shared_shim, k20, &got) == ZICL_OK);
        CHECK(!Zicl_IsNone(got));  /* new key present in the copy */
        Zicl_ShimDiscardChanges(&shared_shim);
        Zicl_DropRef(k20);
        Zicl_DropRef(shared);  /* the new copy */
        Zicl_DropRef(dv);       /* the original, now refcount 1 */
    }

    /* Dict remove. */
    {
        Zicl_Val kv[4] = { Zicl_NewLong(1), Zicl_NewLong(11), Zicl_NewLong(2), Zicl_NewLong(22) };
        Zicl_Dict *dict = Zicl_NewDict(kv, 4);
        Zicl_Val dv = Zicl_BoxDict(dict);
        Zicl_Dict *md = NULL;
        CHECK(Zicl_AsDictMut(NULL, dv, &md) == ZICL_OK);
        CHECK(md != NULL);
        bool removed = false;
        CHECK(Zicl_DictRemove(NULL, md, Zicl_NewLong(1), &removed) == ZICL_OK);
        CHECK(removed);
        CHECK(Zicl_DictLength(md) == 2);
        Zicl_Val k1 = Zicl_NewLong(1);
        Zicl_Shim dv_shim = Zicl_NewShim(dv);
        Zicl_OptVal got;
        CHECK(Zicl_ShimDictGet(NULL, &dv_shim, k1, &got) == ZICL_OK);
        CHECK(Zicl_IsNone(got));  /* gone */
        Zicl_ShimDiscardChanges(&dv_shim);
        Zicl_DropRef(k1);
        Zicl_DropRef(dv);
    }

    /* Dict shimmer writeback: replace a key's value in place with a shimmered
     * form of the same string rep, so the dict's cached string rep is preserved
     * (the second Zicl_GetString returns the same pointer as the first). The
     * key must already be present. Distinct from the ZICL_SWAP dup-branch
     * commit. */
    {
        Zicl_Val kv[2] = { Zicl_NewLong(1), Zicl_NewLong(11) };
        Zicl_Dict *dict = Zicl_NewDict(kv, 2);
        Zicl_Val dv = Zicl_BoxDict(dict);
        int len = -1;
        const char *s1 = Zicl_GetString(dv, &len);
        CHECK(s1 != NULL);
        Zicl_Val k1 = Zicl_NewLong(1);
        CHECK(Zicl_DictShimmerWriteback(dict, k1, Zicl_NewLong(11)) == ZICL_OK);
        int len2 = -1;
        const char *s2 = Zicl_GetString(dv, &len2);
        CHECK(s2 == s1);  /* string rep not regenerated */
        Zicl_DropRef(k1);
        Zicl_DropRef(dv);
    }

    /* Dict link: build a fresh dict with a ~parent hash reference, leaving
     * both inputs untouched, and confirm a key that only the parent has
     * resolves through the link. */
    {
        Zicl_Val parent_kv[2] = { Zicl_NewLong(100), Zicl_NewLong(1000) };
        Zicl_Dict *parent = Zicl_NewDict(parent_kv, 2);
        Zicl_Val pv = Zicl_BoxDict(parent);

        Zicl_Val child_kv[2] = { Zicl_NewLong(1), Zicl_NewLong(11) };
        Zicl_Dict *child = Zicl_NewDict(child_kv, 2);

        Zicl_Dict *linked = Zicl_DictLink(child, pv);
        CHECK(linked != NULL);
        CHECK(Zicl_DictLength(linked) == 4);  /* ~parent plus child's one pair (keys + values) */
        CHECK(Zicl_DictLength(child) == 2);   /* child untouched */

        int klen = -1;
        const char *k0 = Zicl_GetString(Zicl_DictItems(linked)[0], &klen);
        CHECK(klen == 7 && memcmp(k0, "~parent", 7) == 0);

        Zicl_Val lv = Zicl_BoxDict(linked);
        int llen = -1;
        const char *ls = Zicl_GetString(lv, &llen);
        char buf[512];
        snprintf(buf, sizeof(buf), "dict get {%.*s} 100", llen, ls);
        CHECK(Zicl_Eval(interp, buf) == ZICL_OK);
        int rlen = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &rlen);
        CHECK(rlen == 4 && memcmp(got, "1000", 4) == 0);

        Zicl_DropRef(lv);
        Zicl_DropRef(pv);
        Zicl_DropRefDict(child);
    }

    /* Source copy-on-write: in-place branch (uniquely owned, annotate file and line). */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "script text", 11) == ZICL_OK);
        Zicl_Source *ms = Zicl_AsSourceMut(s);
        CHECK(ms != NULL);  /* shimmered in place, no copy */
        ZICL_SWAP(&ms->file_name, Zicl_InternStr("file.tcl"));
        ms->line = 20;
        CHECK(Zicl_AsSource(s) != NULL);
        CHECK(strcmp(Zicl_SourceGetFilename(s), "file.tcl") == 0);
        CHECK(Zicl_SourceGetLine(s) == 20);
        Zicl_DropRef(s);
    }

    /* Source shimmer-from-string: a plain string shimmers to a Source in place,
     * starting with an empty location, which the mutable view then fills in. */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "raw script", 10) == ZICL_OK);
        CHECK(Zicl_AsSource(s) == NULL);  /* still a plain string */

        Zicl_Source *ms = Zicl_AsSourceMut(s);
        CHECK(ms != NULL);  /* shimmered to a Source in place, no copy */
        CHECK(Zicl_SourceGetLine(s) == 1);  /* default 1:1 location to start */
        CHECK(ms->column == 1);
        ms->line = 42;
        CHECK(Zicl_SourceGetLine(s) == 42);
        /* The string rep is preserved through the shimmer. */
        int len = -1;
        const char *got = Zicl_GetString(s, &len);
        CHECK(got != NULL && len == 10 && strcmp(got, "raw script") == 0);
        Zicl_DropRef(s);
    }

    /* Source copy-on-write: dup branch (shared, copy once, write back). */
    {
        Zicl_Val s;
        CHECK(Zicl_NewString(&s, "more script", 11) == ZICL_OK);
        Zicl_Source *init_src = Zicl_AsSourceMut(s);
        CHECK(init_src != NULL);
        ZICL_SWAP(&init_src->file_name, Zicl_InternStr("other.tcl"));
        init_src->line = 1;
        Zicl_Val shared = Zicl_Ref(s);  /* refcount 2 */

        Zicl_Source *ms = Zicl_AsSourceMut(shared);
        CHECK(ms == NULL);  /* shared: must dup */
        ms = Zicl_DupAsSource(shared);
        CHECK(ms != NULL);
        ms->line = 99;
        CHECK(Zicl_SourceGetLine(shared) == 1);  /* original untouched */

        /* A Source carries no lookup state, so the generic swap is the commit
         * path -- no specialized writeback is needed. */
        ZICL_SWAP(&shared, Zicl_BoxSource(ms));
        CHECK(Zicl_SourceGetLine(shared) == 99);
        Zicl_DropRef(shared);  /* the new copy */
        Zicl_DropRef(s);       /* the original, now refcount 1 */
    }

    /* SetErrorString: reports the message as an error result. Returns ZICL_ERR
     * on the success path (never ZICL_OK), and the result string is the message. */
    {
        CHECK(Zicl_SetErrorString(interp, "boom", -1) == ZICL_ERR);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 4 && strcmp(got, "boom") == 0);

        /* Length-prefixed form. */
        CHECK(Zicl_SetErrorString(interp, "nope123", 4) == ZICL_ERR);
        got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 4 && strcmp(got, "nope") == 0);
    }

    /* Eval: run a NUL-terminated script string, read the result off the
     * interpreter. ZICL_OK on success, ZICL_ERR on a script error (with the
     * message as the result), ZICL_OOM if boxing the string fails. */
    {
        CHECK(Zicl_Eval(interp, "expr {6 * 7}") == ZICL_OK);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 2 && strcmp(got, "42") == 0);

        /* A script error leaves the message as the result and returns ZICL_ERR. */
        CHECK(Zicl_Eval(interp, "set") == ZICL_ERR);
        got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len > 0);  /* usage message */

        /* A top-level `return` surfaces as ZICL_PROPAGATE (not swallowed). */
        CHECK(Zicl_Eval(interp, "return 5") == ZICL_PROPAGATE);
        got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 1 && got[0] == '5');
    }

    /* Closures: ShimmerToClosure resolves a shim into a borrowed handle,
     * RefClosure/DropRefClosure keep an owned handle across calls, GetBody
     * reads its source location, and CallClosure invokes it -- possibly more
     * than once. [fn] leaves a closure value as the eval result; argv[0] is the
     * name slot callClosure expects (unused for a plain, non-method closure). */
    {
        CHECK(Zicl_Eval(interp, "fn {a b} { + $a $b }") == ZICL_OK);
        Zicl_Val closure_value = Zicl_Ref(Zicl_GetResult(interp));
        Zicl_Shim closure_shim = Zicl_NewShim(closure_value);

        const Zicl_Closure *borrowed = NULL;
        CHECK(Zicl_ShimmerToClosure(NULL, &closure_shim, &borrowed) == ZICL_OK);
        CHECK(borrowed != NULL);
        Zicl_Closure *closure = Zicl_RefClosure(borrowed);
        Zicl_ShimDiscardChanges(&closure_shim);

        /* The tokenizer wraps every literal word as a Source carrying a
         * relative line number, even without a file (evalString, not
         * evalFile, produced this script), so the filename is unset. */
        int blen = -1;
        const char *body = Zicl_GetString(Zicl_ClosureGetBody(closure), &blen);
        CHECK(body != NULL && blen > 0);
        CHECK(Zicl_AsSource(Zicl_ClosureGetBody(closure)) != NULL);
        CHECK(Zicl_SourceGetFilename(Zicl_ClosureGetBody(closure)) == NULL);
        CHECK(Zicl_SourceGetLine(Zicl_ClosureGetBody(closure)) >= 1);

        Zicl_Shim argv[3] = {
            Zicl_NewShim(closure_value),  /* name slot, unused */
            Zicl_NewShim(Zicl_NewLong(10)),
            Zicl_NewShim(Zicl_NewLong(20)),
        };
        CHECK(Zicl_CallClosure(interp, closure, 3, argv) == ZICL_OK);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 2 && memcmp(got, "30", 2) == 0);

        /* The same handle can be called again. */
        Zicl_Shim argv2[3] = {
            Zicl_NewShim(closure_value),
            Zicl_NewShim(Zicl_NewLong(1)),
            Zicl_NewShim(Zicl_NewLong(2)),
        };
        CHECK(Zicl_CallClosure(interp, closure, 3, argv2) == ZICL_OK);
        got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 1 && got[0] == '3');

        Zicl_DropRefClosure(closure);
        Zicl_DropRef(closure_value);

        /* A [method] closure is rejected by Zicl_ShimmerToClosure with ZICL_ERR,
         * matching plain command dispatch when a method is invoked as a
         * function. */
        CHECK(Zicl_Eval(interp, "method {self} {} { }") == ZICL_OK);
        Zicl_Shim method_shim = Zicl_NewShim(Zicl_GetResult(interp));
        const Zicl_Closure *method = NULL;
        Zicl_ErrDet method_det = ZICL_ERR_DET_INIT;
        CHECK(Zicl_ShimmerToClosure(&method_det, &method_shim, &method) == ZICL_ERR);
        CHECK(method == NULL);
        CHECK(Zicl_IsSome(method_det.message));
        CHECK(strstr(Zicl_ErrDetMessage(&method_det), "method") != NULL);
        Zicl_ErrDetClear(&method_det);
        Zicl_ShimDiscardChanges(&method_shim);
    }

    /* GetClosureNameBeingEvaluated: ZICL_NONE at the top level, the closure's
     * name once one is running. */
    {
        CHECK(Zicl_CreateCommand(interp, "whoami", whoami_cmd, "current closure name", 0, 0) == ZICL_OK);

        CHECK(Zicl_Eval(interp, "whoami") == ZICL_OK);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && strcmp(got, "(none)") == 0);

        CHECK(Zicl_Eval(interp, "fn myproc {} { whoami }; myproc") == ZICL_OK);
        got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && strcmp(got, "myproc") == 0);
    }

    /* Zicl_CallClosure runs a [tailcall] the closure body issues, rather than
     * handing back ZICL_TAILCALL with the target left unrun: it dispatches
     * through the same invokeCommand loop that consumes a tailcall for an
     * ordinary command call, instead of calling callClosure on its own. */
    {
        CHECK(Zicl_Eval(interp, "fn tc_b {} { return tailcalled }") == ZICL_OK);
        CHECK(Zicl_Eval(interp, "fn tc_a {} { tailcall tc_b }") == ZICL_OK);
        Zicl_Val closure_value = Zicl_Ref(Zicl_GetResult(interp));
        Zicl_Shim closure_shim = Zicl_NewShim(closure_value);

        const Zicl_Closure *closure = NULL;
        CHECK(Zicl_ShimmerToClosure(NULL, &closure_shim, &closure) == ZICL_OK);

        Zicl_Shim argv[1] = { Zicl_NewShim(closure_value) };
        CHECK(Zicl_CallClosure(interp, closure, 1, argv) == ZICL_OK);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 10 && memcmp(got, "tailcalled", 10) == 0);

        Zicl_ShimDiscardChanges(&closure_shim);
        Zicl_DropRef(closure_value);
    }

    /* Local arena snapshot/rewind: rendering an inline integer's string rep
     * allocates from the thread arena, so a snapshot taken across it advances,
     * and rewinding to the earlier snapshot restores the watermark exactly. */
    {
        Zicl_ArenaSnapshot a = Zicl_LocalArenaTakeSnapshot();
        int len = -1;
        (void)Zicl_GetString(Zicl_NewLong(123456789), &len);  /* arena-allocated */
        Zicl_ArenaSnapshot b = Zicl_LocalArenaTakeSnapshot();
        CHECK(b.end_index > a.end_index || b.current != a.current);  /* advanced */
        Zicl_LocalArenaRestore(a);
        Zicl_ArenaSnapshot c = Zicl_LocalArenaTakeSnapshot();
        CHECK(c.current == a.current && c.end_index == a.end_index);  /* restored */
    }

    /* Cooperative stop: a command calls Zicl_RequestStop, and the eval unwinds
     * at the next command boundary with ZICL_EXIT. The command after `stopit`
     * never runs, and the flag persists until Zicl_ClearStop resets it. */
    {
        CHECK(Zicl_CreateCommand(interp, "stopit", stop_cmd, "stop the interpreter", 0, 0) == ZICL_OK);
        CHECK(!Zicl_StopRequested(interp));
        CHECK(Zicl_Eval(interp, "stopit; set x 99") == ZICL_EXIT);
        CHECK(Zicl_StopRequested(interp));
        Zicl_ClearStop(interp);
        CHECK(!Zicl_StopRequested(interp));
        /* Reusable after a clear: a later eval runs normally. */
        CHECK(Zicl_Eval(interp, "expr {1 + 1}") == ZICL_OK);
        int len = -1;
        const char *got = Zicl_GetString(Zicl_GetResult(interp), &len);
        CHECK(got != NULL && len == 1 && got[0] == '2');
    }

    /* Custom native object types: a POD struct living inline in the 48-byte
     * body, ref-counted and duplicated through the same Object machinery
     * every built-in type uses. */
    {
        Point2D *body;
        Zicl_Obj *obj = Zicl_NewObj(&point2d_vtable, sizeof(Point2D), (void **)&body);
        CHECK(obj != NULL);
        body->x = 3.0;
        body->y = 4.0;

        Zicl_Val v = Zicl_BoxObject(obj);
        CHECK(Zicl_RefCount(v) == 1);

        /* Recognized by its own vtable, by address, not structurally. */
        Point2D *seen = (Point2D *)Zicl_AsObjBody(v, &point2d_vtable);
        CHECK(seen == body);
        CHECK(seen->x == 3.0 && seen->y == 4.0);
        CHECK(Zicl_AsObjBody(v, &other_vtable) == NULL);

        /* update_string is called lazily, on first need, via Zicl_SetObjectString. */
        const char *str = Zicl_String(v);
        CHECK(str != NULL && strcmp(str, "3.0 4.0") == 0);

        /* Duplicate goes through point2d_duplicate: independent object, same
         * field values. */
        Zicl_Val dup;
        CHECK(Zicl_Duplicate(v, &dup) == ZICL_OK);
        Point2D *dup_body = (Point2D *)Zicl_AsObjBody(dup, &point2d_vtable);
        CHECK(dup_body != NULL && dup_body != body);
        CHECK(dup_body->x == 3.0 && dup_body->y == 4.0);

        Zicl_DropRef(dup);
        Zicl_DropRef(v);
    }

    /* A struct too big to fit inline (BigStruct is 128 bytes, well over
     * ZICL_OBJECT_BODY_MAX_SIZE): the vtable's own callbacks decide to box
     * it, storing a pointer inline instead of the struct itself. Zicl's
     * Object code never needs to know this one is out-of-line. */
    {
        BigStruct **body;
        Zicl_Obj *obj = Zicl_NewObj(&bigstruct_vtable, sizeof(BigStruct *), (void **)&body);
        CHECK(obj != NULL);
        *body = (BigStruct *)malloc(sizeof(BigStruct));
        CHECK(*body != NULL);
        memset((*body)->payload, 'a', sizeof((*body)->payload));

        Zicl_Val v = Zicl_BoxObject(obj);
        Zicl_Val dup;
        CHECK(Zicl_Duplicate(v, &dup) == ZICL_OK);
        BigStruct **dup_body = (BigStruct **)Zicl_AsObjBody(dup, &bigstruct_vtable);
        CHECK(dup_body != NULL && *dup_body != *body);  /* independently malloc'd */
        CHECK(memcmp((*dup_body)->payload, (*body)->payload, sizeof((*body)->payload)) == 0);

        Zicl_DropRef(dup);
        Zicl_DropRef(v);  /* exercises bigstruct_free_internal_rep */
    }

    /* enumerate_struct, exercised end to end via a deliberate, permanent
     * leak: Zicl_LeakCheckAll (called once below, at the very end of main --
     * see its own docs for why it's shutdown-only) walks it, driving
     * AddField, FollowStruct, and FollowValue. Not released on purpose. */
    {
        Wrapper *body;
        Zicl_Obj *obj = Zicl_NewObj(&wrapper_vtable, sizeof(Wrapper), (void **)&body);
        CHECK(obj != NULL);
        body->inner.tag = 42;
        CHECK(Zicl_NewString(&body->label, "leaked-on-purpose", -1) == ZICL_OK);
    }

    Zicl_InterpDestroy(interp);
    Zicl_LeakCheckAll();
    Zicl_DeinitThread();
    Zicl_DeinitGlobals();

    printf("c API smoke test passed\n");
    return 0;
}