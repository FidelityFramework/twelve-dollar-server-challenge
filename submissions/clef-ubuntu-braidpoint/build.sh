#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

COMPOSER_DLL="${COMPOSER_DLL:-/home/hhh/repos/Composer/src/bin/Debug/net10.0/Composer.dll}"
DOTNET_BIN="${DOTNET_BIN:-dotnet}"
LEASE_FSX="${LEASE_FSX:-/home/hhh/repos/speakez-lab/Tools/Bozzetto/scripts/lease.fsx}"

mkdir -p "$SCRIPT_DIR/build/sqlite" "$SCRIPT_DIR/bin" "$SCRIPT_DIR/targets"

if [[ ! -f "$SCRIPT_DIR/build/sqlite/libsqlite3_challenge.a" ]]; then
    if [[ -f "$SCRIPT_DIR/build/audit-composer/sqlite/libsqlite3_challenge.a" ]]; then
        cp -f "$SCRIPT_DIR/build/audit-composer/sqlite/libsqlite3_challenge.a" "$SCRIPT_DIR/build/sqlite/libsqlite3_challenge.a"
    else
        SQLITE_SRC="${SQLITE_SRC:-/home/hhh/repos/twelve-dollar-server-challenge/submissions/rust-iouring-rkkautsar/sqlite/sqlite3.c}"
        clang --target=x86_64-unknown-linux-gnu -O2 -flto=thin -fPIC \
            -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION \
            -c "$SQLITE_SRC" -o "$SCRIPT_DIR/build/sqlite/sqlite3.o"
        llvm-ar rcsD "$SCRIPT_DIR/build/sqlite/libsqlite3_challenge.a" "$SCRIPT_DIR/build/sqlite/sqlite3.o"
    fi
fi

if [[ -f "$LEASE_FSX" ]]; then
    "$DOTNET_BIN" fsi "$LEASE_FSX" full-build "$SCRIPT_DIR/ChallengeServer.fidproj" -- \
        "$DOTNET_BIN" "$COMPOSER_DLL" compile --no-color \
        --output "$SCRIPT_DIR/bin/server" \
        --artifacts-dir "$SCRIPT_DIR/targets" \
        "$SCRIPT_DIR/ChallengeServer.fidproj"
else
    "$DOTNET_BIN" "$COMPOSER_DLL" compile --no-color \
        --output "$SCRIPT_DIR/bin/server" \
        --artifacts-dir "$SCRIPT_DIR/targets" \
        "$SCRIPT_DIR/ChallengeServer.fidproj"
fi

chmod +x "$SCRIPT_DIR/bin/server" "$SCRIPT_DIR/start.sh"
if readelf -d "$SCRIPT_DIR/bin/server" | grep -q "libsqlite3"; then
    echo "ERROR: bin/server still carries dynamic DT_NEEDED for libsqlite3" >&2
    exit 1
fi
env -u JWT_SECRET -u SQLITE_PATH CLEF_VERIFY_PROOFS_ONLY=1 timeout 10s "$SCRIPT_DIR/bin/server"
