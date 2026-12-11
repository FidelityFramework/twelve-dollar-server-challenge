#!/usr/bin/env bash
# Runs once as root on a clean Ubuntu 24.04 x86_64 host.
# Installs LLVM/MLIR/LLD/clang (for static SQLite amalgamation compilation) and utilities.
# Zero .NET runtime or SDK is installed or used.
#
# Note: clef 0.5.0-selfhost is currently a local/private pre-release native binary.
# On a fresh CI box, set CLEF_TARBALL_URL (+ CLEF_TARBALL_SHA256) or pre-install `clef`
# on PATH (e.g. /usr/local/bin/clef or ~/.local/bin/clef).
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
    ca-certificates \
    clang \
    curl \
    liburing-dev \
    lld \
    llvm \
    mlir-tools \
    unzip

if [[ -n "${CLEF_TARBALL_URL:-}" ]]; then
    tmp_tgz="$(mktemp)"
    curl -fsSL -o "$tmp_tgz" "$CLEF_TARBALL_URL"
    if [[ -n "${CLEF_TARBALL_SHA256:-}" ]]; then
        actual="$(sha256sum "$tmp_tgz" | cut -d' ' -f1)"
        if [[ "$actual" != "$CLEF_TARBALL_SHA256" ]]; then
            echo "ERROR: clef tarball sha256 mismatch: got $actual" >&2
            rm -f "$tmp_tgz"
            exit 1
        fi
    fi
    tar -C /usr/local/bin -xzf "$tmp_tgz"
    rm -f "$tmp_tgz"
fi
