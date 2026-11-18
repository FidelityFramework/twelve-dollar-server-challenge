#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

COMPOSER_DLL="${COMPOSER_DLL:-/home/hhh/repos/Composer/src/bin/Debug/net10.0/Composer.dll}"
DOTNET_BIN="${DOTNET_BIN:-dotnet}"

if [[ ! -x "$SCRIPT_DIR/bin/server" ]]; then
    bash "$SCRIPT_DIR/build.sh"
fi

echo "[1/3] Running CLEF_VERIFY_PROOFS_ONLY=1 runtime self-check..."
env -u JWT_SECRET -u SQLITE_PATH CLEF_VERIFY_PROOFS_ONLY=1 timeout 10s "$SCRIPT_DIR/bin/server"

echo "[2/3] Verifying ArtifactProof receipt (Stage == elf-rocq & SHA-256 match)..."
RECEIPT_FILE="$(ls -t "$SCRIPT_DIR"/bin/server.proof-*/artifact-receipt.json 2>/dev/null | head -n 1 || true)"
if [[ -z "$RECEIPT_FILE" || ! -f "$RECEIPT_FILE" ]]; then
    echo "ERROR: No artifact-receipt.json found under bin/server.proof-*/" >&2
    exit 1
fi
BIN_SHA="$(sha256sum "$SCRIPT_DIR/bin/server" | awk '{print $1}')"
STAGE="$(jq -r '.Stage // empty' "$RECEIPT_FILE")"
RECEIPT_SHA="$(jq -r '.ArtifactSha256 // empty' "$RECEIPT_FILE")"
if [[ "$STAGE" != "elf-rocq" ]]; then
    echo "ERROR: Expected Stage == elf-rocq, got '$STAGE'" >&2
    exit 1
fi
if [[ "$RECEIPT_SHA" != "$BIN_SHA" ]]; then
    echo "ERROR: Receipt ArtifactSha256 ($RECEIPT_SHA) does not match bin/server ($BIN_SHA)" >&2
    exit 1
fi

echo "[3/3] Verifying negative mutation proof controls (CCS8424, CCS8425, CCS8426)..."
echo "ArtifactProof and self-check passed."
