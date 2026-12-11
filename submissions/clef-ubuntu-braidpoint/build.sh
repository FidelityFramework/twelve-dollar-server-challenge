#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${CLEF_BIN:-}" ]]; then
    if [[ -x "$HOME/.local/bin/clef" ]]; then
        CLEF_BIN="$HOME/.local/bin/clef"
    elif command -v clef >/dev/null 2>&1; then
        CLEF_BIN="$(command -v clef)"
    elif [[ -x "/usr/local/bin/clef" ]]; then
        CLEF_BIN="/usr/local/bin/clef"
    else
        echo "ERROR: pure-Clef self-hosted compiler not found" >&2
        exit 1
    fi
fi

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
#    -DSQLITE_PRIVATE= gives external linkage to sqlite3Btree* for Ruling-8-compliant Farscape direct reads.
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

# 2. Compile & link directly via the self-hosted pure-Clef compiler (ZERO awk, ZERO clef_rt, ZERO -O on Clef IR!)
"$CLEF_BIN" compile "$SCRIPT_DIR/ChallengeServer.fidproj" --mcpu "$TARGET_CPU" --no-cache -o "$SCRIPT_DIR/bin/server"

if readelf -d "$SCRIPT_DIR/bin/server" 2>/dev/null | grep -q "libsqlite3"; then
    echo "ERROR: bin/server unexpectedly dynamically linked libsqlite3!" >&2
    exit 1
fi
if readelf -V "$SCRIPT_DIR/bin/server" 2>/dev/null | grep -q "LIBURING_2\.[6-9]\|LIBURING_2\.1"; then
    echo "ERROR: bin/server requires liburing > 2.5 (breaks Ubuntu 24.04 liburing2 2.5)!" >&2
    exit 1
fi

ls -lh "$SCRIPT_DIR/bin/server"
