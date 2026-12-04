#!/bin/bash
# Builds FlashRaw's C library (Rust) into Vendor/FlashRaw/lib/libflashraw_capi.a.
# Pinned to a known-good commit; the header in Sources/CFlashRaw/include matches it.
set -euo pipefail
cd "$(dirname "$0")/.."

FLASHRAW_REPO="${FLASHRAW_REPO:-https://github.com/ybouane/flashraw}"
FLASHRAW_COMMIT="${FLASHRAW_COMMIT:-144b28ea712206a5b5fa0ca6794a9de4b77250e9}"
OUT="Vendor/FlashRaw/lib"
STAMP="Vendor/FlashRaw/COMMIT"

if [[ -f "$OUT/libflashraw_capi.a" && -f "$STAMP" && "$(cat "$STAMP")" == "$FLASHRAW_COMMIT" ]]; then
  echo "✓ FlashRaw $FLASHRAW_COMMIT already built"
  exit 0
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "Rust is needed to build FlashRaw: https://rustup.rs (curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh)" >&2
  exit 1
fi

SRC="build/flashraw-src"
if [[ ! -d "$SRC/.git" ]]; then
  rm -rf "$SRC"
  git clone --quiet "$FLASHRAW_REPO" "$SRC"
fi
git -C "$SRC" fetch --quiet origin "$FLASHRAW_COMMIT" 2>/dev/null || git -C "$SRC" fetch --quiet origin
git -C "$SRC" checkout --quiet "$FLASHRAW_COMMIT"

echo "→ Building FlashRaw $(git -C "$SRC" describe --tags --always 2>/dev/null || echo "$FLASHRAW_COMMIT")…"
TARGET_ARGS=()
if [[ "$(uname)" == "Darwin" ]]; then
  export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
  rustup target add aarch64-apple-darwin >/dev/null 2>&1 || true
  TARGET_ARGS=(--target aarch64-apple-darwin)
fi
(cd "$SRC" && cargo build --release --locked -p flashraw-capi "${TARGET_ARGS[@]}")

mkdir -p "$OUT"
if [[ ${#TARGET_ARGS[@]} -gt 0 ]]; then
  cp "$SRC/target/aarch64-apple-darwin/release/libflashraw_capi.a" "$OUT/"
else
  cp "$SRC/target/release/libflashraw_capi.a" "$OUT/"
fi
if ! diff -q "$SRC/crates/flashraw-capi/include/flashraw.h" Sources/CFlashRaw/include/flashraw.h >/dev/null; then
  echo "warning: FlashRaw's header differs from Sources/CFlashRaw/include/flashraw.h" >&2
fi
echo "$FLASHRAW_COMMIT" > "$STAMP"
echo "✓ $OUT/libflashraw_capi.a ($(du -h "$OUT/libflashraw_capi.a" | cut -f1 | tr -d ' '))"
