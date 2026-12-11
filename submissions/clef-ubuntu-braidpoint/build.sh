#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${CLEF_BIN:-}" ]]; then
    if command -v clef >/dev/null 2>&1; then
        CLEF_BIN="$(command -v clef)"
    elif [[ -x "/usr/local/bin/clef" ]]; then
        CLEF_BIN="/usr/local/bin/clef"
    else
        CLEF_BIN="$HOME/.local/bin/clef"
    fi
fi

if [[ ! -x "$CLEF_BIN" ]]; then
    echo "ERROR: pure-Clef self-hosted compiler not found at $CLEF_BIN" >&2
    exit 1
fi

for tool in mlir-opt mlir-translate llvm-as ld.lld llvm-ar clang; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: required LLVM/MLIR toolchain binary not found in PATH: $tool" >&2
        exit 1
    fi
done

# Target platform ISA: Cascade Lake Xeon Platinum 8260 & modern AVX-512 hosts -> x86-64-v4
# (AVX-512VL/BW/F/DQ/CD + AVX2 + BMI1/2 + POPCNT). Override with TARGET_CPU if cross-targeting.
if [[ -z "${TARGET_CPU:-}" ]]; then
    if grep -qw avx512bw /proc/cpuinfo 2>/dev/null && grep -qw avx512vl /proc/cpuinfo 2>/dev/null; then
        TARGET_CPU="x86-64-v4"
    elif grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
        TARGET_CPU="x86-64-v3"
    else
        TARGET_CPU="x86-64-v2"
    fi
fi

SQLITE_VER="3540100"
SQLITE_YEAR="2026"
SQLITE_SHA256="0a9c8e34352dad46006aa82836d5383bff9dc6bc9ce5a60553c05aa30e6ad1f9"

mkdir -p "$SCRIPT_DIR/build/sqlite" "$SCRIPT_DIR/bin"

# 1. Pre-compile pinned unmodified SQLite 3.54.1 amalgamation into static archive build/sqlite/libsqlite3.a.
#    -DSQLITE_PRIVATE= gives external linkage to sqlite3Btree* for Ruling-8-compliant Farscape direct reads
#    (zero C shim, zero private BtCursor field mutations).
if [[ ! -f "$SCRIPT_DIR/build/sqlite/libsqlite3.a" ]]; then
    if [[ -n "${SQLITE_SRC:-}" && -f "${SQLITE_SRC}" ]]; then
        SRC_C="$SQLITE_SRC"
    elif [[ -f "$SCRIPT_DIR/build/sqlite/sqlite3.c" ]]; then
        SRC_C="$SCRIPT_DIR/build/sqlite/sqlite3.c"
    else
        curl -fsSL --retry 3 -o "$SCRIPT_DIR/build/sqlite/sqlite.zip" \
            "https://sqlite.org/${SQLITE_YEAR}/sqlite-amalgamation-${SQLITE_VER}.zip"
        actual="$(sha256sum "$SCRIPT_DIR/build/sqlite/sqlite.zip" | cut -d' ' -f1)"
        if [[ "$actual" != "$SQLITE_SHA256" ]]; then
            echo "ERROR: SQLite amalgamation sha256 mismatch: got $actual" >&2
            exit 1
        fi
        unzip -oj "$SCRIPT_DIR/build/sqlite/sqlite.zip" '*/sqlite3.c' '*/sqlite3.h' -d "$SCRIPT_DIR/build/sqlite" || true
        if [[ ! -f "$SCRIPT_DIR/build/sqlite/sqlite3.c" ]] && command -v python3 >/dev/null 2>&1; then
            python3 - "$SCRIPT_DIR/build/sqlite/sqlite.zip" "$SCRIPT_DIR/build/sqlite" <<'PY'
import sys, zipfile, os
with zipfile.ZipFile(sys.argv[1]) as zf:
    for n in zf.namelist():
        if n.endswith("sqlite3.c") or n.endswith("sqlite3.h"):
            with open(os.path.join(sys.argv[2], os.path.basename(n)), "wb") as f:
                f.write(zf.read(n))
PY
        fi
        SRC_C="$SCRIPT_DIR/build/sqlite/sqlite3.c"
    fi

    clang --target=x86_64-unknown-linux-gnu -O3 -march="$TARGET_CPU" -fPIC -fno-semantic-interposition -Wno-everything \
        -DSQLITE_PRIVATE= \
        -DSQLITE_THREADSAFE=2 \
        -DSQLITE_DEFAULT_MEMSTATUS=0 \
        -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 \
        -DSQLITE_DQS=0 \
        -DSQLITE_LIKE_DOESNT_MATCH_BLOBS \
        -DSQLITE_MAX_EXPR_DEPTH=0 \
        -DSQLITE_OMIT_DEPRECATED \
        -DSQLITE_OMIT_LOAD_EXTENSION \
        -DSQLITE_OMIT_PROGRESS_CALLBACK \
        -DSQLITE_OMIT_SHARED_CACHE \
        -DSQLITE_OMIT_AUTOINIT \
        -DSQLITE_OMIT_UTF16 \
        -DSQLITE_OMIT_TRACE \
        -DSQLITE_OMIT_COMPLETE \
        -DSQLITE_OMIT_GET_TABLE \
        -DSQLITE_OMIT_TCL_VARIABLE \
        -DSQLITE_USE_ALLOCA \
        -DHAVE_FDATASYNC=1 \
        -DHAVE_POSIX_FALLOCATE=1 \
        -DHAVE_USLEEP=1 \
        -c "$SRC_C" -o "$SCRIPT_DIR/build/sqlite/sqlite3.o"
    llvm-ar rcsD "$SCRIPT_DIR/build/sqlite/libsqlite3.a" "$SCRIPT_DIR/build/sqlite/sqlite3.o"
fi

# 2. Compile pure Clef + Farscape Fidelity.SQLite bindings -> portable MLIR
WORK_DIR="$SCRIPT_DIR/build/ir"
mkdir -p "$WORK_DIR"
MLIR="$WORK_DIR/server.mlir"
LLVM_DIALECT_BC="$WORK_DIR/server.mlir.bc"
RAW_LL="$WORK_DIR/server.raw.ll"
PATCHED_LL="$WORK_DIR/server.ll"
SERVER_BC="$WORK_DIR/server.bc"

"$CLEF_BIN" compile "$SCRIPT_DIR/ChallengeServer.fidproj" --emit-ir -o "$MLIR"

# 3. Dialect conversion ONLY (portable MLIR -> LLVM dialect -> LLVM IR, zero optimization passes)
mlir-opt --mlir-disable-threading --verify-each=false \
    --pass-pipeline='builtin.module(expand-strided-metadata,lower-affine,convert-vector-to-llvm,convert-scf-to-cf,convert-cf-to-llvm{index-bitwidth=64},finalize-memref-to-llvm{index-bitwidth=64},convert-math-to-llvm,convert-index-to-llvm{index-bitwidth=64},convert-arith-to-llvm{index-bitwidth=64},convert-func-to-llvm{index-bitwidth=64},reconcile-unrealized-casts)' \
    --emit-bytecode "$MLIR" -o "$LLVM_DIALECT_BC"

mlir-translate --mlir-to-llvmir "$LLVM_DIALECT_BC" -o "$RAW_LL"

# 4. Emit target datalayout/triple + minimal pure-LLVM-IR POSIX/atomic/syscall runtime stubs (zero C glue)
HAS_WRITE=0
if grep -q '^declare i64 @write(i32, i64, i64)$' "$RAW_LL"; then
    HAS_WRITE=1
fi
HAS_PTHREAD_CREATE=0
if grep -q '^declare i32 @pthread_create(' "$RAW_LL"; then
    HAS_PTHREAD_CREATE=1
fi
HAS_PTHREAD_DETACH=0
if grep -q '^declare i32 @pthread_detach(' "$RAW_LL"; then
    HAS_PTHREAD_DETACH=1
fi
HAS_FREE=0
if grep -q '^declare void @free(ptr)' "$RAW_LL"; then
    HAS_FREE=1
fi

awk -v has_write="$HAS_WRITE" -v has_pt="$HAS_PTHREAD_CREATE" -v has_pd="$HAS_PTHREAD_DETACH" -v has_free="$HAS_FREE" '
BEGIN {
    print "target datalayout = \"e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128\""
    print "target triple = \"x86_64-unknown-linux-gnu\""
    if (has_write == 0) {
        print "declare i64 @write(i32, i64, i64)"
    }
    print "declare void @llvm.memcpy.p0.p0.i64(ptr noalias writeonly, ptr noalias readonly, i64, i1 immarg)"
    print "declare void @llvm.memset.p0.i64(ptr writeonly, i8, i64, i1 immarg)"
}
$0 == "declare i32 @__phg_write_stdout(ptr, ptr, i64, i64, i64, i64)" {
    print "define i32 @__phg_write_stdout(ptr %alloc, ptr %aligned, i64 %off, i64 %sz, i64 %stride, i64 %len) {"
    print "  %p = getelementptr i8, ptr %aligned, i64 %off"
    print "  %pi = ptrtoint ptr %p to i64"
    print "  %ret = call i64 @write(i32 1, i64 %pi, i64 %len)"
    print "  %r32 = trunc i64 %ret to i32"
    print "  ret i32 %r32"
    print "}"
    next
}
$0 == "declare i32 @__phg_write_stderr(ptr, ptr, i64, i64, i64, i64)" {
    print "define i32 @__phg_write_stderr(ptr %alloc, ptr %aligned, i64 %off, i64 %sz, i64 %stride, i64 %len) {"
    print "  %p = getelementptr i8, ptr %aligned, i64 %off"
    print "  %pi = ptrtoint ptr %p to i64"
    print "  %ret = call i64 @write(i32 2, i64 %pi, i64 %len)"
    print "  %r32 = trunc i64 %ret to i32"
    print "  ret i32 %r32"
    print "}"
    next
}
$0 == "declare i64 @__phg_cstr_try_zero_copy(ptr, ptr, i64, i64, i64)" {
    print "define i64 @__phg_cstr_try_zero_copy(ptr %alloc, ptr %aligned, i64 %off, i64 %len, i64 %stride) {"
    print "entry:"
    print "  %base = getelementptr i8, ptr %aligned, i64 %off"
    print "  br label %scan"
    print "scan:"
    print "  %i = phi i64 [ 0, %entry ], [ %inext, %cont ]"
    print "  %atEnd = icmp sge i64 %i, %len"
    print "  br i1 %atEnd, label %checkTerm, label %checkByte"
    print "checkByte:"
    print "  %bp = getelementptr i8, ptr %base, i64 %i"
    print "  %bv = load i8, ptr %bp, align 1"
    print "  %hasInnerNul = icmp eq i8 %bv, 0"
    print "  br i1 %hasInnerNul, label %reject, label %cont"
    print "cont:"
    print "  %inext = add i64 %i, 1"
    print "  br label %scan"
    print "checkTerm:"
    print "  %endp = getelementptr i8, ptr %base, i64 %len"
    print "  %term = load i8, ptr %endp, align 1"
    print "  %isNul = icmp eq i8 %term, 0"
    print "  %addr = ptrtoint ptr %base to i64"
    print "  %res = select i1 %isNul, i64 %addr, i64 0"
    print "  ret i64 %res"
    print "reject:"
    print "  ret i64 0"
    print "}"
    next
}
$0 == "declare i64 @__clef_buf_addr(i64)" {
    print "define i64 @__clef_buf_addr(i64 %p) { ret i64 %p }"
    next
}
$0 == "declare i64 @__clef_str_addr(i64)" {
    print "define i64 @__clef_str_addr(i64 %p) { ret i64 %p }"
    next
}
$0 == "declare void @__clef_free(i64)" {
    if (has_free == 0) {
        print "declare void @free(ptr)"
        has_free = 1
    }
    print "define void @__clef_free(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  call void @free(ptr %p)"
    print "  ret void"
    print "}"
    next
}
$0 == "declare i64 @__clef_i64_addr(i64)" {
    print "define i64 @__clef_i64_addr(i64 %p) { ret i64 %p }"
    next
}
$0 == "declare i64 @__clef_load_u8(i64)" {
    print "define i64 @__clef_load_u8(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load i8, ptr %p, align 1"
    print "  %r = zext i8 %v to i64"
    print "  ret i64 %r"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_u16(i64)" {
    print "define i64 @__clef_load_u16(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load i16, ptr %p, align 1"
    print "  %r = zext i16 %v to i64"
    print "  ret i64 %r"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_u32(i64)" {
    print "define i64 @__clef_load_u32(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load i32, ptr %p, align 1"
    print "  %r = zext i32 %v to i64"
    print "  ret i64 %r"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_i32(i64)" {
    print "define i64 @__clef_load_i32(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load i32, ptr %p, align 1"
    print "  %r = sext i32 %v to i64"
    print "  ret i64 %r"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_i64(i64)" {
    print "define i64 @__clef_load_i64(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load i64, ptr %p, align 1"
    print "  ret i64 %v"
    print "}"
    next
}
$0 == "declare void @__clef_store_u8(i64, i64)" {
    print "define void @__clef_store_u8(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %t = trunc i64 %v to i8"
    print "  store i8 %t, ptr %p, align 1"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_store_u16(i64, i64)" {
    print "define void @__clef_store_u16(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %t = trunc i64 %v to i16"
    print "  store i16 %t, ptr %p, align 1"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_store_u32(i64, i64)" {
    print "define void @__clef_store_u32(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %t = trunc i64 %v to i32"
    print "  store i32 %t, ptr %p, align 1"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_store_i64(i64, i64)" {
    print "define void @__clef_store_i64(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  store i64 %v, ptr %p, align 1"
    print "  ret void"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_acq_u32(i64)" {
    print "define i64 @__clef_load_acq_u32(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load atomic i32, ptr %p acquire, align 4"
    print "  %r = zext i32 %v to i64"
    print "  ret i64 %r"
    print "}"
    next
}
$0 == "declare void @__clef_store_rel_u32(i64, i64)" {
    print "define void @__clef_store_rel_u32(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %t = trunc i64 %v to i32"
    print "  store atomic i32 %t, ptr %p release, align 4"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_store_rel_u16(i64, i64)" {
    print "define void @__clef_store_rel_u16(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %t = trunc i64 %v to i16"
    print "  store atomic i16 %t, ptr %p release, align 2"
    print "  ret void"
    print "}"
    next
}
$0 == "declare i64 @__clef_load_acq_i64(i64)" {
    print "define i64 @__clef_load_acq_i64(i64 %a) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  %v = load atomic i64, ptr %p acquire, align 8"
    print "  ret i64 %v"
    print "}"
    next
}
$0 == "declare void @__clef_store_rel_i64(i64, i64)" {
    print "define void @__clef_store_rel_i64(i64 %a, i64 %v) {"
    print "  %p = inttoptr i64 %a to ptr"
    print "  store atomic i64 %v, ptr %p release, align 8"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_memcpy_raw(i64, i64, i64)" {
    print "define void @__clef_memcpy_raw(i64 %dst, i64 %src, i64 %len) {"
    print "entry:"
    print "  %d = inttoptr i64 %dst to ptr"
    print "  %s = inttoptr i64 %src to ptr"
    print "  %le32 = icmp ule i64 %len, 32"
    print "  br i1 %le32, label %small, label %big"
    print "small:"
    print "  %ge16 = icmp uge i64 %len, 16"
    print "  br i1 %ge16, label %s16, label %lt16"
    print "s16:"
    print "  %v0 = load <16 x i8>, ptr %s, align 1"
    print "  %tOff16 = sub i64 %len, 16"
    print "  %s1 = getelementptr i8, ptr %s, i64 %tOff16"
    print "  %d1 = getelementptr i8, ptr %d, i64 %tOff16"
    print "  %v1 = load <16 x i8>, ptr %s1, align 1"
    print "  store <16 x i8> %v0, ptr %d, align 1"
    print "  store <16 x i8> %v1, ptr %d1, align 1"
    print "  ret void"
    print "lt16:"
    print "  %ge8 = icmp uge i64 %len, 8"
    print "  br i1 %ge8, label %s8, label %big"
    print "s8:"
    print "  %q0 = load i64, ptr %s, align 1"
    print "  %tOff8 = sub i64 %len, 8"
    print "  %sq1 = getelementptr i8, ptr %s, i64 %tOff8"
    print "  %dq1 = getelementptr i8, ptr %d, i64 %tOff8"
    print "  %q1 = load i64, ptr %sq1, align 1"
    print "  store i64 %q0, ptr %d, align 1"
    print "  store i64 %q1, ptr %dq1, align 1"
    print "  ret void"
    print "big:"
    print "  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 %len, i1 false)"
    print "  ret void"
    print "}"
    next
}
$0 == "declare void @__clef_memset_raw(i64, i64, i64)" {
    print "define void @__clef_memset_raw(i64 %dst, i64 %v, i64 %len) {"
    print "entry:"
    print "  %d = inttoptr i64 %dst to ptr"
    print "  %isZero = icmp eq i64 %v, 0"
    print "  %is64 = icmp eq i64 %len, 64"
    print "  %fast64 = and i1 %isZero, %is64"
    print "  br i1 %fast64, label %z64, label %slow"
    print "z64:"
    print "  store <32 x i8> zeroinitializer, ptr %d, align 1"
    print "  %d32 = getelementptr i8, ptr %d, i64 32"
    print "  store <32 x i8> zeroinitializer, ptr %d32, align 1"
    print "  ret void"
    print "slow:"
    print "  %b = trunc i64 %v to i8"
    print "  call void @llvm.memset.p0.i64(ptr %d, i8 %b, i64 %len, i1 false)"
    print "  ret void"
    print "}"
    next
}
$0 == "declare i64 @__clef_syscall6(i64, i64, i64, i64, i64, i64, i64)" {
    print "define i64 @__clef_syscall6(i64 %nr, i64 %a1, i64 %a2, i64 %a3, i64 %a4, i64 %a5, i64 %a6) {"
    print "  %ret = call i64 asm sideeffect \"syscall\", \"={rax},{rax},{rdi},{rsi},{rdx},{r10},{r8},{r9},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}\"(i64 %nr, i64 %a1, i64 %a2, i64 %a3, i64 %a4, i64 %a5, i64 %a6)"
    print "  ret i64 %ret"
    print "}"
    next
}
$0 == "declare i32 @__clef_spawn_checkpointer(i64)" {
    if (has_pt == 0) {
        print "declare i32 @pthread_create(ptr, ptr, ptr, ptr)"
        has_pt = 1
    }
    if (has_pd == 0) {
        print "declare i32 @pthread_detach(i64)"
        has_pd = 1
    }
    print "define internal ptr @__clef_ckpt_trampoline(ptr %arg) {"
    print "  %ai = ptrtoint ptr %arg to i64"
    print "  %r = call i64 @clef_checkpointerThreadMain(i64 %ai)"
    print "  ret ptr null"
    print "}"
    print "define i32 @__clef_spawn_checkpointer(i64 %ctxAddr) {"
    print "  %tid = alloca i64, align 8"
    print "  %arg = inttoptr i64 %ctxAddr to ptr"
    print "  %rc = call i32 @pthread_create(ptr %tid, ptr null, ptr @__clef_ckpt_trampoline, ptr %arg)"
    print "  %ok = icmp eq i32 %rc, 0"
    print "  br i1 %ok, label %det, label %done"
    print "det:"
    print "  %tval = load i64, ptr %tid, align 8"
    print "  %drc = call i32 @pthread_detach(i64 %tval)"
    print "  br label %done"
    print "done:"
    print "  ret i32 %rc"
    print "}"
    next
}
$0 == "declare i32 @__clef_pcache2_install()" {
    # sqlite3_pcache_methods2 callback trampolines: C ABI (ptr / i32 / unsigned) <-> Clef i64, nothing else.
    print "declare i32 @sqlite3_config(i32, ...)"
    print "define internal i32 @__clef_pc_init(ptr %a) {"
    print "  %ai = ptrtoint ptr %a to i64"
    print "  %r = call i64 @clef_pcacheInit(i64 %ai)"
    print "  %t = trunc i64 %r to i32"
    print "  ret i32 %t"
    print "}"
    print "define internal void @__clef_pc_shutdown(ptr %a) {"
    print "  %ai = ptrtoint ptr %a to i64"
    print "  %r = call i64 @clef_pcacheShutdown(i64 %ai)"
    print "  ret void"
    print "}"
    print "define internal ptr @__clef_pc_create(i32 %szPage, i32 %szExtra, i32 %purgeable) {"
    print "  %a = sext i32 %szPage to i64"
    print "  %b = sext i32 %szExtra to i64"
    print "  %c = sext i32 %purgeable to i64"
    print "  %r = call i64 @clef_pcacheCreate(i64 %a, i64 %b, i64 %c)"
    print "  %p = inttoptr i64 %r to ptr"
    print "  ret ptr %p"
    print "}"
    print "define internal void @__clef_pc_cachesize(ptr %c, i32 %n) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %ni = sext i32 %n to i64"
    print "  %r = call i64 @clef_pcacheCachesize(i64 %ci, i64 %ni)"
    print "  ret void"
    print "}"
    print "define internal i32 @__clef_pc_pagecount(ptr %c) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %r = call i64 @clef_pcachePagecount(i64 %ci)"
    print "  %t = trunc i64 %r to i32"
    print "  ret i32 %t"
    print "}"
    print "define internal ptr @__clef_pc_fetch(ptr %c, i32 %key, i32 %createFlag) {"
    # Hit path inlined here so a cached xFetch makes zero calls at --lto-O0. Mirrors pcacheFetch in
    # src/PageCache.clef: PC_DIRECT_CAP=4194304, PC_HDR_BYTES=4096, PG_STATE=20, PG_PINNED=1.
    print "  %k = zext i32 %key to i64"
    print "  %direct = icmp ult i32 %key, 4194304"
    print "  br i1 %direct, label %probe, label %slow"
    print "probe:"
    print "  %dir = getelementptr i8, ptr %c, i64 4096"
    print "  %slotPtr = getelementptr ptr, ptr %dir, i64 %k"
    print "  %pg = load ptr, ptr %slotPtr, align 8"
    print "  %miss = icmp eq ptr %pg, null"
    print "  br i1 %miss, label %absent, label %hit"
    print "hit:"
    print "  %st = getelementptr i8, ptr %pg, i64 20"
    print "  store i32 1, ptr %st, align 4"
    print "  ret ptr %pg"
    print "absent:"
    print "  %nocreate = icmp eq i32 %createFlag, 0"
    print "  br i1 %nocreate, label %none, label %slow"
    print "none:"
    print "  ret ptr null"
    print "slow:"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %f = sext i32 %createFlag to i64"
    print "  %r = call i64 @clef_pcacheFetch(i64 %ci, i64 %k, i64 %f)"
    print "  %p = inttoptr i64 %r to ptr"
    print "  ret ptr %p"
    print "}"
    print "define internal void @__clef_pc_unpin(ptr %c, ptr %pg, i32 %discard) {"
    # Mirrors pcacheUnpin: PG_STATE=20, PG_WARM=2, PC_ANYUNPIN=80. Only a discard calls into Clef.
    print "  %keep = icmp eq i32 %discard, 0"
    print "  br i1 %keep, label %warm, label %slow"
    print "warm:"
    print "  %st = getelementptr i8, ptr %pg, i64 20"
    print "  store i32 2, ptr %st, align 4"
    print "  %any = getelementptr i8, ptr %c, i64 80"
    print "  store i64 1, ptr %any, align 8"
    print "  ret void"
    print "slow:"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %pi = ptrtoint ptr %pg to i64"
    print "  %d = sext i32 %discard to i64"
    print "  %r = call i64 @clef_pcacheUnpin(i64 %ci, i64 %pi, i64 %d)"
    print "  ret void"
    print "}"
    print "define internal void @__clef_pc_rekey(ptr %c, ptr %pg, i32 %oldKey, i32 %newKey) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %pi = ptrtoint ptr %pg to i64"
    print "  %o = zext i32 %oldKey to i64"
    print "  %n = zext i32 %newKey to i64"
    print "  %r = call i64 @clef_pcacheRekey(i64 %ci, i64 %pi, i64 %o, i64 %n)"
    print "  ret void"
    print "}"
    print "define internal void @__clef_pc_truncate(ptr %c, i32 %iLimit) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %l = zext i32 %iLimit to i64"
    print "  %r = call i64 @clef_pcacheTruncate(i64 %ci, i64 %l)"
    print "  ret void"
    print "}"
    print "define internal void @__clef_pc_destroy(ptr %c) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %r = call i64 @clef_pcacheDestroy(i64 %ci)"
    print "  ret void"
    print "}"
    print "define internal void @__clef_pc_shrink(ptr %c) {"
    print "  %ci = ptrtoint ptr %c to i64"
    print "  %r = call i64 @clef_pcacheShrink(i64 %ci)"
    print "  ret void"
    print "}"
    # struct sqlite3_pcache_methods2 { int iVersion; void *pArg; xInit; xShutdown; xCreate; xCachesize;
    #   xPagecount; xFetch; xUnpin; xRekey; xTruncate; xDestroy; xShrink; } (SQLite copies it)
    print "@__clef_pcache2_methods = internal global { i32, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr } { i32 1, ptr null, ptr @__clef_pc_init, ptr @__clef_pc_shutdown, ptr @__clef_pc_create, ptr @__clef_pc_cachesize, ptr @__clef_pc_pagecount, ptr @__clef_pc_fetch, ptr @__clef_pc_unpin, ptr @__clef_pc_rekey, ptr @__clef_pc_truncate, ptr @__clef_pc_destroy, ptr @__clef_pc_shrink }, align 8"
    print "define i32 @__clef_pcache2_install() {"
    print "  %rc = call i32 (i32, ...) @sqlite3_config(i32 18, ptr @__clef_pcache2_methods)"
    print "  ret i32 %rc"
    print "}"
    next
}
{ print }
' "$RAW_LL" > "$PATCHED_LL.tmp"

# Ensure source_filename precedes injected declarations
awk '/^source_filename =/ { sf=$0; next } NR<=2 && /^target / { print; next } !done && /^declare / { if (sf != "") print sf; done=1 } { print } END { if (!done && sf != "") print sf }' \
    "$PATCHED_LL.tmp" > "$PATCHED_LL"

# 5. Assemble LLVM IR -> bitcode and link directly with ld.lld
#    Strict LLVM -> LLD architecture: ZERO llc, ZERO opt, ZERO -O (--lto-O0), explicit platform ISA (-mcpu=$TARGET_CPU)
llvm-as "$PATCHED_LL" -o "$SERVER_BC"

CRT_DIR="/usr/lib"
[[ -f "/usr/lib/x86_64-linux-gnu/crt1.o" ]] && CRT_DIR="/usr/lib/x86_64-linux-gnu"

ld.lld --build-id=none \
    --lto-O0 \
    --mllvm=-mcpu="$TARGET_CPU" \
    --dynamic-linker=/lib64/ld-linux-x86-64.so.2 \
    -L"$CRT_DIR" \
    "$CRT_DIR/crt1.o" "$CRT_DIR/crti.o" \
    "$SERVER_BC" \
    "$SCRIPT_DIR/build/sqlite/libsqlite3.a" \
    -lm -lc \
    "$CRT_DIR/crtn.o" \
    -o "$SCRIPT_DIR/bin/server" --no-rosegment

chmod +x "$SCRIPT_DIR/bin/server" "$SCRIPT_DIR/start.sh"

# Verify the pure-Clef pcache2 backend is linked and registered (no silent fallback to pcache1)
if ! grep -q '^define i32 @__clef_pcache2_install()' "$PATCHED_LL"; then
    echo "ERROR: pcache2 install glue was not emitted (extern declaration shape changed?)" >&2
    exit 1
fi

# Verify SQLite is statically linked (zero dynamic libsqlite3 dependency)
if readelf -d "$SCRIPT_DIR/bin/server" | grep -q "libsqlite3"; then
    echo "ERROR: bin/server still carries dynamic DT_NEEDED for libsqlite3" >&2
    exit 1
fi
echo "Built $SCRIPT_DIR/bin/server (pure Clef LLVM -> LLD --lto-O0 -mcpu=$TARGET_CPU + static SQLite 3.54.1, zero llc, zero opt, zero .NET)"
