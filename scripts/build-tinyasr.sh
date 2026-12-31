#!/usr/bin/env bash
# Rebuilds Vendor/TinyASR.xcframework from Telegram's TinyASR source (Apache-2.0). Needs Rust (https://rustup.rs).
# The language packs in Sources/EvooCore/TinyPacks.swift are pinned to the same commit: change both together.
set -euo pipefail
cd "$(dirname "$0")/.."
REV="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
LIB="Vendor/TinyASR.xcframework/macos-arm64"
SRC="$(mktemp -d)"
trap 'rm -rf "$SRC"' EXIT
git -C "$SRC" init -q
git -C "$SRC" fetch -q --depth 1 --filter=blob:none https://github.com/dkaraush/tinyasr.git "$REV"
git -C "$SRC" sparse-checkout set --no-cone '/*' '!/models' '!/web' # 1.3 GB of models the build doesn't need
git -C "$SRC" checkout -q "$REV"
(cd "$SRC" && MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --features c-api)
cp "$SRC/target/release/libtinyasr.a" "$LIB/libtinyasr.a"
strip -S -x "$LIB/libtinyasr.a"
cp "$SRC/include/tinyasr.h" "$LIB/Headers/"
cp "$SRC/LICENSE" Vendor/TinyASR-LICENSE
echo "Built $LIB/libtinyasr.a from $REV"
